import AVFoundation
import EditorCore
import ImageIO
import Observation
import UniformTypeIdentifiers

/// Preview size. Lower settings use less GPU time and memory; exports are always full size.
public enum PreviewQuality: Int, CaseIterable, Sendable {
    case fast = 540, balanced = 720, sharp = 1080, full = 1440
    public var title: String {
        switch self {
        case .fast: "Fast (540p)"
        case .balanced: "Balanced (720p)"
        case .sharp: "Sharp (1080p)"
        case .full: "2K (1440p)"
        }
    }
}

/// Plays the project. Edits arrive through `show`, which does the least work that will display them.
@MainActor @Observable public final class Playback {
    @ObservationIgnored public let player = AVPlayer()
    public private(set) var time = MediaTime.zero
    public private(set) var isPlaying = false
    public private(set) var problem: String?
    public var quality: PreviewQuality = .balanced { didSet { if quality != oldValue { show(project, force: true) } } }

    @ObservationIgnored private var project = Project(name: "")
    @ObservationIgnored private var timeline: Timeline?
    @ObservationIgnored private var building = false
    @ObservationIgnored private var stale = false
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var seekTarget: MediaTime?
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var endWatch: NSObjectProtocol?

    public init() {
        player.actionAtItemEnd = .pause
        player.automaticallyWaitsToMinimizeStalling = false
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying, !self.seeking else { return }
                self.time = MediaTime(t)
            }
        }
    }

    /// Releases the player and its decoders. Call when a project tab goes to the background or closes.
    public func suspend() {
        pause()
        player.replaceCurrentItem(with: nil)
        timeline = nil
    }

    public func tearDown() {
        suspend()
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
        if let endWatch { NotificationCenter.default.removeObserver(endWatch) }
        endWatch = nil
    }

    public func show(_ p: Project, force: Bool = false) {
        project = p
        if !force, let t = timeline, t.signature == Timeline.signature(p), let item = player.currentItem {
            item.videoComposition = t.videoComposition(p, size: p.canvas.size(shortSide: quality.rawValue))
            item.audioMix = t.audioMix(p)
            if !isPlaying { refresh() }
            return
        }
        // Edits that arrive during a build collapse into one more build with the newest project.
        if building { stale = true; return }
        building = true
        Task { await build() }
    }

    private func build() async {
        repeat {
            stale = false
            let p = project
            do {
                let t = try await Timeline(p)
                if stale { continue }
                install(t, p)
                problem = nil
            } catch { problem = error.localizedDescription }
        } while stale
        building = false
    }

    private func install(_ t: Timeline, _ p: Project) {
        timeline = t
        if time > p.duration { time = p.duration }
        guard p.duration > .zero else { pause(); player.replaceCurrentItem(with: nil); return }
        let item = AVPlayerItem(asset: t.composition)
        item.videoComposition = t.videoComposition(p, size: p.canvas.size(shortSide: quality.rawValue))
        item.audioMix = t.audioMix(p)
        item.audioTimePitchAlgorithm = .spectral
        item.preferredForwardBufferDuration = 1
        if let endWatch { NotificationCenter.default.removeObserver(endWatch) }
        endWatch = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reachedEnd() }
        }
        player.replaceCurrentItem(with: item)
        seeking = false
        seekTarget = time
        chase()
        if isPlaying { player.play() }
    }

    private func reachedEnd() { isPlaying = false; time = project.duration }

    public func toggle() { isPlaying ? pause() : play() }
    public func play() {
        guard player.currentItem != nil || building else { return }
        if time >= project.duration - project.minimumClip { seek(.zero) }
        isPlaying = true
        player.play()
    }
    public func pause() { isPlaying = false; player.pause() }

    public func seek(_ t: MediaTime) {
        time = min(max(t, .zero), project.duration)
        seekTarget = time
        chase()
    }
    public func step(frames: Int) {
        pause()
        seek((time + MediaTime(seconds: Double(frames) / project.canvas.fps)).snapped(toFPS: project.canvas.fps))
    }
    private func refresh() { seekTarget = time; chase() }

    /// One seek at a time, always to the latest target. Queuing every drag event is what makes scrubbing lag.
    private func chase() {
        guard !seeking, let target = seekTarget, player.currentItem != nil else { return }
        seekTarget = nil
        seeking = true
        // The last frame ends at `duration`, so asking for exactly that time would show nothing.
        let t = min(target, max(.zero, project.duration - project.minimumClip))
        player.seek(to: t.cm, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.seeking = false
                    self.chase()
                }
            }
        }
    }
}

public enum FrameGrabber {
    /// The finished picture at `t`, drawn by the same compositor as playback and export.
    public static func image(_ p: Project, at t: MediaTime, maxSide: Int, clean: Bool = false) async throws -> CGImage {
        var p = p
        if clean { p.tracks.removeAll { $0.kind == .text || $0.kind == .caption } }
        guard p.duration > .zero, t >= .zero, t < p.duration else { throw MediaError.noFrame }
        let long = p.canvas.size(shortSide: 1000), k = Double(maxSide) / Double(max(long.width, long.height))
        let size = p.canvas.size(shortSide: Int(1000 * k))
        let timeline = try await Timeline(p)
        let g = AVAssetImageGenerator(asset: timeline.composition)
        g.videoComposition = timeline.videoComposition(p, size: size)
        g.requestedTimeToleranceBefore = .zero
        g.requestedTimeToleranceAfter = .zero
        return try await g.image(at: t.cm).image
    }

    public static func encode(_ i: CGImage, as type: UTType, quality: Double = 0.8) throws -> Data {
        let d = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(d, type.identifier as CFString, 1, nil) else { throw MediaError.noFrame }
        CGImageDestinationAddImage(dst, i, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { throw MediaError.noFrame }
        return d as Data
    }
}
