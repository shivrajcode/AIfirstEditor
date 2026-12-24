import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import EditorCore
import Metal

/// Draws every frame, for the preview, for export and for the pictures an AI asks to see.
/// Decoding stays in the media engine as YUV; Core Image merges the whole layer stack into a few GPU passes.
final class Compositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    /// One context for the process. Intermediates are not cached, because each video frame is drawn once.
    static let context: CIContext = {
        let options: [CIContextOption: Any] = [.cacheIntermediates: false, .name: "AIFirstEditor.compositor"]
        if let q = MTLCreateSystemDefaultDevice()?.makeCommandQueue() { return CIContext(mtlCommandQueue: q, options: options) }
        return CIContext(options: options)
    }()
    static let rec709 = CGColorSpace(name: CGColorSpace.itur_709)!

    private let queue = DispatchQueue(label: "compositor", qos: .userInteractive)
    private let lock = NSLock()
    private var generation = 0

    let sourcePixelBufferAttributes: [String: any Sendable]? = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange],
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    func renderContextChanged(_ c: AVVideoCompositionRenderContext) {}

    func cancelAllPendingVideoCompositionRequests() { lock.withLock { generation += 1 } }

    func startRequest(_ r: AVAsynchronousVideoCompositionRequest) {
        let g = lock.withLock { generation }
        queue.async { [self] in
            autoreleasepool {
                if lock.withLock({ generation != g }) { r.finishCancelledRequest(); return }
                guard let i = r.videoCompositionInstruction as? Instruction, let out = r.renderContext.newPixelBuffer() else {
                    r.finish(with: MediaError.noFrame); return
                }
                let size = r.renderContext.size
                let image = Self.draw(i, at: MediaTime(r.compositionTime), size: size) { r.sourceFrame(byTrackID: $0) }
                let dst = CIRenderDestination(pixelBuffer: out)
                dst.colorSpace = Self.rec709
                dst.alphaMode = .none
                do {
                    // Waiting here caps the work in flight at one frame, which keeps memory flat.
                    try Self.context.startTask(toRender: image, from: CGRect(origin: .zero, size: size), to: dst, at: .zero).waitUntilCompleted()
                    r.finish(withComposedVideoFrame: out)
                } catch { r.finish(with: error) }
            }
        }
    }

    static func draw(_ i: Instruction, at t: MediaTime, size: CGSize, frame: (CMPersistentTrackID) -> CVPixelBuffer?) -> CIImage {
        let canvas = CGRect(origin: .zero, size: size)
        var out = CIImage(color: CIColor(red: i.background.r, green: i.background.g, blue: i.background.b)).cropped(to: canvas)
        for l in i.layers {
            var image: CIImage?
            switch l.source {
            case .track(let id, let tf, let natural):
                image = frame(id).map { upright(CIImage(cvPixelBuffer: $0), tf, natural) }.map { place($0, l, t, size) }
            case .still(let path): image = StillStore.image(path).map { place($0, l, t, size) }
            case .missing(let name):
                var x = TextContent("Missing file\n\(name)"); x.size = 4; x.background = RGBA(0.6, 0.1, 0.1); x.shadow = false; x.animation = .none
                image = TextRenderer.draw(x, clip: l.clip, at: t, size: size)
            case .text:
                switch l.clip.content {
                case .text(let x): image = TextRenderer.draw(x, clip: l.clip, at: t, size: size)
                case .caption(let w): image = TextRenderer.draw(caption: w, style: i.style, clip: l.clip, at: t, size: size)
                case .media: break
                }
            }
            guard var img = image else { continue }
            img = enter(img, l, t, canvas)
            out = img.composited(over: out)
        }
        return out.cropped(to: canvas)
    }

    /// Applies the rotation a phone stores in the file. AVFoundation uses a top-left origin and Core Image a bottom-left one.
    private static func upright(_ i: CIImage, _ t: CGAffineTransform, _ natural: CGSize) -> CIImage {
        guard !t.isIdentity else { return i }
        let flipped = i.transformed(by: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: i.extent.height)).transformed(by: t)
        let e = flipped.extent
        return flipped.transformed(by: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -e.minX, ty: e.maxY))
    }

    private static func place(_ source: CIImage, _ l: Layer, _ t: MediaTime, _ size: CGSize) -> CIImage {
        let k = l.clip.look, e = source.extent
        guard e.width > 0, e.height > 0 else { return source }
        let box = CGRect(x: k.frame.x * size.width, y: (1 - k.frame.y - k.frame.h) * size.height, width: k.frame.w * size.width, height: k.frame.h * size.height)
        guard box.width >= 1, box.height >= 1 else { return CIImage.empty() }

        let sx = box.width / e.width, sy = box.height / e.height
        let p = min(max(l.clip.duration.ticks > 0 ? (t - l.clip.start).seconds / l.clip.duration.seconds : 0, 0), 1)
        let motion: Double = switch k.motion {
        case .none: 1
        case .zoomIn: 1 + 0.12 * p
        case .zoomOut: 1.12 - 0.12 * p
        case .punchIn: 1 + 0.15 * min(1, (t - l.clip.start).seconds / 0.18)
        }
        let s = (k.fit == .fill ? max(sx, sy) : min(sx, sy)) * max(k.zoom, 0.01) * motion

        var tf = CGAffineTransform(translationX: box.midX + k.offsetX * size.width, y: box.midY - k.offsetY * size.height)
        tf = tf.rotated(by: -k.rotation * .pi / 180).scaledBy(x: s, y: s).translatedBy(x: -e.midX, y: -e.midY)
        // Colour first, on the smaller of the two sizes, then geometry.
        var img = s < 1 ? grade(source.transformed(by: tf, highQualityDownsample: true), k, t, size) : grade(source, k, t, size).transformed(by: tf)
        img = img.cropped(to: box)
        if k.cornerRadius > 0 {
            let r = CIFilter.roundedRectangleGenerator()
            r.extent = box
            r.radius = Float(k.cornerRadius * min(box.width, box.height) / 2)
            r.color = .white
            if let m = r.outputImage {
                let f = CIFilter.blendWithAlphaMask()
                f.inputImage = img; f.backgroundImage = CIImage.empty(); f.maskImage = m
                img = f.outputImage ?? img
            }
        }
        return img
    }

    private static func grade(_ input: CIImage, _ k: Look, _ t: MediaTime, _ size: CGSize) -> CIImage {
        var i = input
        let e = input.extent
        if k.exposure != 0 { let f = CIFilter.exposureAdjust(); f.inputImage = i; f.ev = Float(k.exposure * 2); i = f.outputImage ?? i }
        if k.contrast != 0 || k.saturation != 0 {
            let f = CIFilter.colorControls()
            f.inputImage = i; f.contrast = Float(1 + k.contrast * 0.5); f.saturation = Float(1 + k.saturation)
            i = f.outputImage ?? i
        }
        if k.temperature != 0 { i = warmth(i, k.temperature) }
        if k.sharpness > 0 { let f = CIFilter.sharpenLuminance(); f.inputImage = i; f.sharpness = Float(k.sharpness * 1.5); i = f.outputImage ?? i }
        for fx in k.effects where fx.amount > 0 { i = apply(fx, i, e, t, min(e.width, e.height)) }
        return i
    }

    private static func warmth(_ i: CIImage, _ v: Double) -> CIImage {
        let f = CIFilter.temperatureAndTint()
        f.inputImage = i
        f.neutral = CIVector(x: 6500, y: 0)
        f.targetNeutral = CIVector(x: 6500 - v * 2500, y: 0)
        return f.outputImage ?? i
    }

    private static func mix(_ a: CIImage, _ b: CIImage?, _ amount: Double) -> CIImage {
        guard let b else { return a }
        let f = CIFilter.dissolveTransition()
        f.inputImage = a; f.targetImage = b; f.time = Float(min(max(amount, 0), 1))
        return f.outputImage?.cropped(to: a.extent) ?? a
    }

    private static func controls(_ i: CIImage, sat: Double = 1, con: Double = 1, bri: Double = 0) -> CIImage? {
        let f = CIFilter.colorControls()
        f.inputImage = i; f.saturation = Float(sat); f.contrast = Float(con); f.brightness = Float(bri)
        return f.outputImage
    }

    private static func apply(_ fx: Effect, _ i: CIImage, _ e: CGRect, _ t: MediaTime, _ short: CGFloat) -> CIImage {
        let a = min(max(fx.amount, 0), 1)
        switch fx.kind {
        case .blur: return i.clampedToExtent().applyingGaussianBlur(sigma: a * short * 0.03).cropped(to: e)
        case .vignette:
            let f = CIFilter.vignetteEffect()
            f.inputImage = i; f.center = CGPoint(x: e.midX, y: e.midY)
            f.radius = Float(hypot(e.width, e.height) * 0.42); f.intensity = Float(a); f.falloff = 0.5
            return f.outputImage?.cropped(to: e) ?? i
        case .softGlow:
            let f = CIFilter.bloom()
            f.inputImage = i.clampedToExtent(); f.intensity = Float(a * 0.9); f.radius = Float(short * 0.02)
            return f.outputImage?.cropped(to: e) ?? i
        case .grain:
            guard let noise = CIFilter.randomGenerator().outputImage else { return i }
            // A new offset each frame makes the grain move; it is derived from time so exports are repeatable.
            let n = Double(t.ticks / 8000 % 997), d = max(1, short / 720)
            let m = CIFilter.colorMatrix()
            m.inputImage = noise.transformed(by: CGAffineTransform(scaleX: d, y: d).translatedBy(x: -n * 37, y: -n * 61))
            m.rVector = CIVector(x: 1, y: 0, z: 0, w: 0); m.gVector = m.rVector; m.bVector = m.rVector
            m.aVector = CIVector(x: 0, y: 0, z: 0, w: 0); m.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            let f = CIFilter.softLightBlendMode()
            f.inputImage = m.outputImage?.cropped(to: e); f.backgroundImage = i
            return mix(i, f.outputImage, a * 0.6)
        case .scanlines:
            let s = CIFilter.stripesGenerator()
            s.color0 = CIColor(red: 0, green: 0, blue: 0, alpha: a * 0.45); s.color1 = .clear
            s.width = Float(max(1, short / 360)); s.sharpness = 0.6
            guard let lines = s.outputImage?.transformed(by: CGAffineTransform(rotationAngle: .pi / 2)).cropped(to: e) else { return i }
            return lines.composited(over: i)
        case .blackAndWhite: return mix(i, controls(i, sat: 0, con: 1.08), a)
        case .vintage:
            let f = CIFilter.sepiaTone(); f.inputImage = controls(i, sat: 0.75, con: 0.92, bri: 0.02); f.intensity = 0.45
            return mix(i, f.outputImage, a)
        case .warm: return warmth(i, a)
        case .cool: return warmth(i, -a)
        case .highContrast: return mix(i, controls(i, sat: 1.1, con: 1.35), a)
        case .faded: return mix(i, controls(i, sat: 0.7, con: 0.78, bri: 0.05), a)
        }
    }

    /// Opacity, fades and the incoming transition.
    private static func enter(_ image: CIImage, _ l: Layer, _ t: MediaTime, _ canvas: CGRect) -> CIImage {
        let c = l.clip
        var img = image, alpha = min(max(c.look.opacity, 0), 1)
        let since = t - c.start, left = l.visible.end - t
        if c.fadeIn > .zero, since < c.fadeIn { alpha *= max(0, since.seconds / c.fadeIn.seconds) }
        if c.fadeOut > .zero, left < c.fadeOut { alpha *= max(0, left.seconds / c.fadeOut.seconds) }
        if let tr = c.transition, l.transitionIn > .zero, since < l.transitionIn {
            let p = max(0, since.seconds / l.transitionIn.seconds), ease = p * p * (3 - 2 * p)
            switch tr.kind {
            case .dissolve: alpha *= ease
            case .slide: img = img.transformed(by: CGAffineTransform(translationX: (1 - ease) * canvas.width, y: 0))
            case .wipe: img = img.cropped(to: CGRect(x: 0, y: 0, width: canvas.width * ease, height: canvas.height))
            }
        }
        return alpha >= 0.999 ? img : faded(img, alpha)
    }

    static func faded(_ i: CIImage, _ alpha: Double) -> CIImage {
        // Core Image pixels are premultiplied, so all four channels scale together.
        let f = CIFilter.colorMatrix(), v = CGFloat(alpha)
        f.inputImage = i
        f.rVector = CIVector(x: 1, y: 0, z: 0, w: 0); f.gVector = CIVector(x: 0, y: 1, z: 0, w: 0); f.bVector = CIVector(x: 0, y: 0, z: 1, w: 0)
        f.aVector = CIVector(x: 0, y: 0, z: 0, w: v)
        return f.outputImage ?? i
    }
}
