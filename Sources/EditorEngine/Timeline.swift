import AVFoundation
import EditorCore

/// One thing to draw during an instruction.
struct Layer {
    enum Source { case track(CMPersistentTrackID, CGAffineTransform, CGSize), still(String), text, missing(String) }
    var clip: Clip
    var source: Source
    /// On-screen time, including the tail that plays under the next clip's transition.
    var visible: TimeSpan
    /// Length of this clip's incoming transition after limiting it to the available media.
    var transitionIn: MediaTime
}

final class Instruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let layers: [Layer]
    let style: CaptionStyle
    let background: RGBA

    init(range: CMTimeRange, layers: [Layer], base: CMPersistentTrackID?, project: Project) {
        timeRange = range
        self.layers = layers
        style = project.captionStyle
        background = project.canvas.background
        let ids = layers.compactMap { l -> CMPersistentTrackID? in if case .track(let id, _, _) = l.source { id } else { nil } }
        requiredSourceTrackIDs = (ids.isEmpty ? base.map { [$0] } ?? [] : ids).map { NSNumber(value: $0) }
    }
}

/// The project turned into something AVFoundation can play. Rebuilding it reloads the player, so it is only
/// done when media placement changes; looks, text and volume are applied on top with `videoComposition` and `audioMix`.
public final class Timeline: @unchecked Sendable {
    public let composition: AVComposition
    public let signature: Int
    let duration: MediaTime
    private let layers: [UUID: (Layer.Source, tail: MediaTime, transitionIn: MediaTime)]
    private let audio: [UUID: (track: CMPersistentTrackID, span: TimeSpan, tail: MediaTime, transitionIn: MediaTime)]
    private let base: CMPersistentTrackID?

    /// Changes only when media placement does.
    public static func signature(_ p: Project) -> Int {
        var h = Hasher()
        h.combine(p.duration)
        for t in p.tracks where t.kind == .video || t.kind == .audio {
            h.combine(t.id)
            for c in t.clips {
                h.combine(c.id); h.combine(c.content); h.combine(c.start); h.combine(c.duration); h.combine(c.speed); h.combine(c.transition); h.combine(c.volume > 0)
            }
        }
        for a in p.assets { h.combine(a.id); h.combine(a.path) }
        return h.finalize()
    }

    public init(_ p: Project) async throws {
        signature = Self.signature(p)
        duration = p.duration
        let comp = AVMutableComposition()
        var layers: [UUID: (Layer.Source, tail: MediaTime, transitionIn: MediaTime)] = [:]
        var audio: [UUID: (track: CMPersistentTrackID, span: TimeSpan, tail: MediaTime, transitionIn: MediaTime)] = [:]
        var covered: [TimeSpan] = []

        for t in p.tracks where t.kind == .video || t.kind == .audio {
            // Two lanes per track: clips joined by a transition overlap, so they alternate.
            var video: [AVMutableCompositionTrack?] = [nil, nil], sound: [AVMutableCompositionTrack?] = [nil, nil]
            var lane = 0
            for (i, c) in t.clips.enumerated() {
                try Task.checkCancellation()
                guard let id = c.assetID, let a = p.asset(id) else { continue }
                let incoming = i > 0 ? Self.transitionLength(from: t.clips[i - 1], to: c, project: p) : .zero
                let tail = i + 1 < t.clips.count ? Self.transitionLength(from: c, to: t.clips[i + 1], project: p) : .zero
                if incoming > .zero { lane = 1 - lane }
                if a.kind == .image {
                    layers[c.id] = (.still(a.path), tail, incoming)
                    continue
                }
                // A missing file leaves a labelled placeholder instead of failing the whole project.
                guard let m = try? await MediaCache.shared.load(a.url) else {
                    layers[c.id] = (.missing(a.name), tail, incoming)
                    continue
                }
                let wanted = TimeSpan(c.sourceStart, c.sourceStart + (c.duration + tail).scaled(by: c.speed)).cm
                func place(_ src: AVAssetTrack, _ range: CMTimeRange, _ dst: AVMutableCompositionTrack) throws -> TimeSpan? {
                    let r = wanted.intersection(range)
                    guard r.isValid, r.duration > .zero else { return nil }
                    let at = c.timelineTime(ofSource: MediaTime(r.start))
                    let length = MediaTime(r.duration).scaled(by: 1 / c.speed)
                    try dst.insertTimeRange(r, of: src, at: at.cm)
                    if c.speed != 1 { dst.scaleTimeRange(CMTimeRange(start: at.cm, duration: r.duration), toDuration: length.cm) }
                    return TimeSpan(at, at + length)
                }
                if t.kind == .video, let v = m.video {
                    if video[lane] == nil { video[lane] = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) }
                    if let dst = video[lane], let span = try place(v, m.videoRange, dst) {
                        layers[c.id] = (.track(dst.trackID, m.transform, m.naturalSize), tail, incoming)
                        covered.append(span)
                    }
                }
                if let s = m.audio, c.volume > 0 || t.kind == .audio {
                    if sound[lane] == nil { sound[lane] = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) }
                    if let dst = sound[lane], let span = try place(s, m.audioRange, dst) { audio[c.id] = (dst.trackID, span, tail, incoming) }
                }
            }
        }

        var base: CMPersistentTrackID?
        let whole = TimeSpan(.zero, p.duration)
        if !whole.isEmpty, TimeSpan.merged(covered) != [whole] {
            let blank = try await BlankMovie.shared.asset()
            if let src = try await blank.loadTracks(withMediaType: .video).first,
               let dst = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
                let r = try await src.load(.timeRange)
                try dst.insertTimeRange(r, of: src, at: .zero)
                dst.scaleTimeRange(r, toDuration: p.duration.cm)
                base = dst.trackID
            }
        }
        self.composition = comp
        self.layers = layers
        self.audio = audio
        self.base = base
    }

    /// How long `a` can keep playing under `b`: limited by both clips and by unused media after `a`'s end.
    static func transitionLength(from a: Clip, to b: Clip, project p: Project) -> MediaTime {
        guard let t = b.transition, a.end == b.start else { return .zero }
        var d = min(t.duration, b.duration.scaled(by: 0.5), a.duration)
        if let asset = a.assetID.flatMap({ p.asset($0) }), asset.kind != .image {
            d = min(d, max(.zero, (asset.duration - a.sourceSpan.end).scaled(by: 1 / a.speed)))
        }
        return d
    }

    public static func frameDuration(_ fps: Double) -> CMTime {
        let whole = fps.rounded()
        return abs(fps - whole * 1000 / 1001) < 0.005 && fps != whole
            ? CMTime(value: 1001, timescale: CMTimeScale(whole * 1000))
            : CMTime(value: 1000, timescale: CMTimeScale((max(fps, 1) * 1000).rounded()))
    }

    public func videoComposition(_ p: Project, size: (width: Int, height: Int)) -> AVVideoComposition? {
        guard duration > .zero else { return nil }
        var visible: [Layer] = []
        for t in p.tracks where t.kind != .audio && !t.isHidden {
            for c in t.clips {
                switch c.content {
                case .media:
                    guard let l = layers[c.id] else { continue }
                    visible.append(Layer(clip: c, source: l.0, visible: TimeSpan(c.start, c.end + l.tail), transitionIn: l.transitionIn))
                case .text, .caption:
                    visible.append(Layer(clip: c, source: .text, visible: c.span, transitionIn: .zero))
                }
            }
        }
        let edges = Set(visible.flatMap { [$0.visible.start, $0.visible.end] } + [.zero, duration]).filter { $0 >= .zero && $0 <= duration }.sorted()
        // `visible` is in draw order; sweep it so long timelines stay cheap.
        var starts = [MediaTime: [Int]](), active = Set<Int>()
        for (i, l) in visible.enumerated() { starts[l.visible.start, default: []].append(i) }
        var out: [Instruction] = []
        for (a, b) in zip(edges, edges.dropFirst()) {
            active.formUnion(starts[a] ?? [])
            active = active.filter { visible[$0].visible.end > a }
            out.append(Instruction(range: TimeSpan(a, b).cm, layers: active.sorted().map { visible[$0] }, base: base, project: p))
        }
        var v = AVVideoComposition.Configuration()
        v.customVideoCompositorClass = Compositor.self
        v.renderSize = CGSize(width: size.width, height: size.height)
        v.frameDuration = Self.frameDuration(p.canvas.fps)
        v.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        v.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        v.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        v.instructions = out
        return AVVideoComposition(configuration: v)
    }

    public func audioMix(_ p: Project) -> AVAudioMix {
        var inputs: [CMPersistentTrackID: AVMutableAudioMixInputParameters] = [:]
        for t in p.tracks {
            for c in t.clips {
                guard let a = audio[c.id] else { continue }
                let q = inputs[a.track] ?? {
                    let q = AVMutableAudioMixInputParameters()
                    q.trackID = a.track
                    q.audioTimePitchAlgorithm = .spectral
                    inputs[a.track] = q
                    return q
                }()
                let v = Float(t.isMuted ? 0 : min(max(c.volume, 0), 1))
                // 4 ms ramps hide the click a hard cut makes in the waveform.
                let tick = MediaTime(seconds: 0.004), half = a.span.duration.scaled(by: 0.5)
                let up = min(max(c.fadeIn, a.transitionIn, tick), half), down = min(max(c.fadeOut, a.tail, tick), half)
                q.setVolumeRamp(fromStartVolume: 0, toEndVolume: v, timeRange: TimeSpan(a.span.start, a.span.start + up).cm)
                q.setVolumeRamp(fromStartVolume: v, toEndVolume: 0, timeRange: TimeSpan(a.span.end - down, a.span.end).cm)
            }
        }
        let m = AVMutableAudioMix()
        m.inputParameters = Array(inputs.values)
        return m
    }
}
