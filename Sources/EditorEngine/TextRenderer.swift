import AppKit
import CoreImage
import EditorCore

/// Draws text and captions to bitmaps. Each distinct look is drawn once and reused until it changes.
enum TextRenderer {
    nonisolated(unsafe) private static let cache: NSCache<NSString, CIImage> = {
        let c = NSCache<NSString, CIImage>(); c.totalCostLimit = 48 << 20; return c
    }()

    private struct Spec: Hashable {
        var parts: [Part]
        var font: String
        var pixels: Double
        var stroke: RGBA?
        var background: RGBA?
        var shadow: Bool
        var maxWidth: Double
        struct Part: Hashable { var text: String; var color: RGBA }
    }

    static func draw(_ x: TextContent, clip: Clip, at t: MediaTime, size: CGSize) -> CIImage? {
        let short = min(size.width, size.height)
        let spec = Spec(parts: [.init(text: x.uppercase ? x.string.uppercased() : x.string, color: x.color)], font: x.font,
                        pixels: x.size / 100 * short, stroke: x.stroke, background: x.background, shadow: x.shadow, maxWidth: size.width * 0.9)
        guard let i = bitmap(spec) else { return nil }
        let since = (t - clip.start).seconds, left = (clip.end - t).seconds
        var scale = 1.0, dy = 0.0, alpha = 1.0
        let p = min(max(since / 0.28, 0), 1), ease = 1 - pow(1 - p, 3)
        switch x.animation {
        case .none: break
        case .fade: alpha = ease
        case .pop: alpha = min(1, p * 2.5); scale = p < 1 ? 0.7 + 0.3 * ease + 0.08 * sin(p * .pi) : 1
        case .slideUp: alpha = ease; dy = -(1 - ease) * short * 0.06
        }
        if x.animation != .none { alpha *= min(max(left / 0.18, 0), 1) }
        let o = position(i, x: x.x * size.width, y: (1 - x.y) * size.height + dy, scale: scale)
        return alpha >= 0.999 ? o : Compositor.faded(o, alpha)
    }

    static func draw(caption words: [CaptionWord], style s: CaptionStyle, clip: Clip, at t: MediaTime, size: CGSize) -> CIImage? {
        guard !words.isEmpty else { return nil }
        let now = t - clip.start
        let active = words.lastIndex { $0.start <= now } ?? 0
        func shown(_ w: CaptionWord) -> String {
            let text = s.uppercase ? w.text.uppercased() : w.text
            return s.singleWord ? text.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:")) : text
        }
        let parts: [Spec.Part] = s.singleWord
            ? [.init(text: shown(words[active]), color: s.highlight)]
            : words.enumerated().map { .init(text: shown($1) + ($0 == words.count - 1 ? "" : " "), color: $0 == active ? s.highlight : s.color) }
        let spec = Spec(parts: parts, font: s.font, pixels: s.size / 100 * min(size.width, size.height), stroke: s.stroke, background: s.background,
                        shadow: s.background == nil, maxWidth: size.width * 0.86)
        guard let i = bitmap(spec) else { return nil }
        let since = (now - (s.singleWord ? words[active].start : .zero)).seconds
        return position(i, x: size.width / 2, y: (1 - s.y) * size.height, scale: 0.88 + 0.12 * min(max(since / 0.09, 0), 1))
    }

    private static func position(_ i: CIImage, x: Double, y: Double, scale: Double) -> CIImage {
        // Whole pixels at rest keep the text crisp.
        let e = i.extent
        return scale == 1
            ? i.transformed(by: CGAffineTransform(translationX: (x - e.width / 2).rounded(), y: (y - e.height / 2).rounded()))
            : i.transformed(by: CGAffineTransform(translationX: x, y: y).scaledBy(x: scale, y: scale).translatedBy(x: -e.width / 2, y: -e.height / 2))
    }

    private static func bitmap(_ s: Spec) -> CIImage? {
        var h = Hasher(); h.combine(s)
        let key = "\(h.finalize())-\(s.parts.map(\.text).joined())" as NSString
        if let i = cache.object(forKey: key) { return i }
        guard s.pixels >= 1, !s.parts.allSatisfy({ $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }

        let font = NSFont(name: s.font, size: s.pixels) ?? .boldSystemFont(ofSize: s.pixels)
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineHeightMultiple = 0.95
        func string(_ extra: (RGBA) -> [NSAttributedString.Key: Any]) -> NSAttributedString {
            let out = NSMutableAttributedString()
            for p in s.parts { out.append(NSAttributedString(string: p.text, attributes: [.font: font, .paragraphStyle: para].merging(extra(p.color)) { $1 })) }
            return out
        }
        func ns(_ c: RGBA) -> NSColor { NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a) }
        let fill = string { [.foregroundColor: ns($0)] }
        let opts: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let fit = fill.boundingRect(with: NSSize(width: s.maxWidth, height: 1e5), options: opts).integral.size
        let pad = (s.pixels * (s.background == nil ? 0.45 : 0.42)).rounded(.up)
        let w = Int(min(fit.width, s.maxWidth) + 2 * pad), hgt = Int(fit.height + 2 * pad)
        guard w > 0, hgt > 0, w < 8192, hgt < 8192,
              let g = CGContext(data: nil, width: w, height: hgt, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let box = NSRect(x: pad, y: pad, width: Double(w) - 2 * pad, height: fit.height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: g, flipped: false)
        if let b = s.background {
            let r = s.pixels * 0.24
            g.setFillColor(ns(b).cgColor)
            g.addPath(CGPath(roundedRect: box.insetBy(dx: -pad * 0.8, dy: -pad * 0.35), cornerWidth: r, cornerHeight: r, transform: nil))
            g.fillPath()
        }
        if s.shadow { g.setShadow(offset: CGSize(width: 0, height: -s.pixels * 0.04), blur: s.pixels * 0.16, color: NSColor.black.withAlphaComponent(0.65).cgColor) }
        if let k = s.stroke {
            g.setLineJoin(.round)
            string { _ in [.strokeColor: ns(k), .strokeWidth: 16] }.draw(with: box, options: opts)
            g.setShadow(offset: .zero, blur: 0, color: nil)
        }
        fill.draw(with: box, options: opts)
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = g.makeImage() else { return nil }
        let i = CIImage(cgImage: cg)
        cache.setObject(i, forKey: key, cost: cg.bytesPerRow * cg.height)
        return i
    }
}
