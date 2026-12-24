import Foundation

/// Loudness of a media file over time, computed once and cached.
public struct AudioLevels: Codable, Hashable, Sendable {
    /// Buckets per second.
    public var rate: Double
    /// Peak amplitude 0...1, for drawing waveforms.
    public var peaks: [Float]
    /// RMS in dBFS, for finding silence.
    public var loudness: [Float]
    public init(rate: Double, peaks: [Float], loudness: [Float]) { self.rate = rate; self.peaks = peaks; self.loudness = loudness }

    /// Level that separates speech from room tone in this recording.
    public var speechThreshold: Float {
        let sorted = loudness.filter { $0 > -90 }.sorted()
        guard !sorted.isEmpty else { return -50 }
        return min(max(sorted[Int(Double(sorted.count - 1) * 0.95)] - 26, -60), -28)
    }
}

public struct TimelineWord: Hashable, Sendable, Identifiable {
    public var index: Int
    public var text: String
    public var span: TimeSpan
    public var clipID: UUID
    public var id: Int { index }
}

extension Project {
    /// Clips that carry speech: anything transcribed with words, or else the sound on video tracks, or else all audio.
    private var dialogueClips: [Clip] {
        let audible = tracks.filter { !$0.isMuted }.flatMap { t in
            t.clips.filter { c in c.volume > 0 && (c.assetID.flatMap { asset($0) }?.hasAudio ?? false) }.map { (t.kind, $0) }
        }
        let spoken = audible.filter { !(transcripts[$0.1.assetID!.uuidString]?.words.isEmpty ?? true) }
        if !spoken.isEmpty { return spoken.map(\.1) }
        let onVideo = audible.filter { $0.0 == .video || $0.1.linkID != nil }
        return (onVideo.isEmpty ? audible : onVideo).map(\.1)
    }

    /// Assets worth transcribing: whatever currently supplies dialogue.
    public var dialogueAssetIDs: [UUID] {
        var seen = Set<UUID>()
        return dialogueClips.sorted { $0.start < $1.start }.compactMap(\.assetID).filter { seen.insert($0).inserted }
    }

    /// Every spoken word at its current timeline position. This is what text-based editing and the AI work from.
    public var timelineWords: [TimelineWord] {
        var out: [(String, TimeSpan, UUID)] = []
        for c in dialogueClips {
            guard let words = transcripts[c.assetID!.uuidString]?.words else { continue }
            let src = c.sourceSpan
            for w in words where src.contains(MediaTime(ticks: (w.start.ticks + w.end.ticks) / 2)) {
                out.append((w.text, TimeSpan(max(c.start, c.timelineTime(ofSource: w.start)), min(c.end, c.timelineTime(ofSource: w.end))), c.id))
            }
        }
        return out.sorted { $0.1.start < $1.1.start }.enumerated().map { TimelineWord(index: $0, text: $1.0, span: $1.1, clipID: $1.2) }
    }

    /// Pauses in the dialogue longer than `minimum`, leaving `padding` of breathing room on each side.
    public func silences(levels: [UUID: AudioLevels], minimum: Double = 0.45, padding: Double = 0.1, thresholdDB: Float? = nil) -> [TimeSpan] {
        let pad = MediaTime(seconds: padding)
        var speech: [TimeSpan] = [], covered: [TimeSpan] = []
        for c in dialogueClips {
            guard let l = levels[c.assetID!], !l.loudness.isEmpty else { continue }
            covered.append(c.span)
            let limit = thresholdDB ?? l.speechThreshold
            let from = max(0, Int(c.sourceSpan.start.seconds * l.rate)), to = min(l.loudness.count, Int((c.sourceSpan.end.seconds * l.rate).rounded(.up)))
            guard from < to else { continue }
            var run: Int?
            for i in from...to {
                let loud = i < to && l.loudness[i] > limit
                if loud, run == nil { run = i }
                if !loud, let r = run {
                    run = nil
                    // Under 60 ms is a click or a breath, not speech.
                    guard Double(i - r) / l.rate >= 0.06 else { continue }
                    let a = c.timelineTime(ofSource: .init(seconds: Double(r) / l.rate)), b = c.timelineTime(ofSource: .init(seconds: Double(i) / l.rate))
                    speech.append(TimeSpan(max(c.start, a - pad), min(c.end, b + pad)))
                }
            }
        }
        let talk = TimeSpan.merged(speech)
        var out: [TimeSpan] = []
        for region in TimeSpan.merged(covered) {
            var cursor = region.start
            for s in talk where s.overlaps(region) {
                if s.start > cursor { out.append(TimeSpan(cursor, s.start)) }
                cursor = max(cursor, s.end)
            }
            if cursor < region.end { out.append(TimeSpan(cursor, region.end)) }
        }
        return out.map { TimeSpan($0.start.snapped(toFPS: canvas.fps), $0.end.snapped(toFPS: canvas.fps)) }
            .filter { $0.duration.seconds + 2 * padding >= minimum && $0.duration >= minimumClip }
    }

    private static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "uhm", "erm", "er", "hmm", "mm", "mmm", "ah"]
    public var fillerWords: [TimelineWord] {
        timelineWords.filter { Self.fillers.contains($0.text.lowercased().trimmingCharacters(in: .punctuationCharacters)) }
    }

    /// Cuts words out of the video by their position in `timelineWords`.
    public mutating func removeWords(_ indices: Set<Int>) throws {
        let words = timelineWords
        let picked = words.filter { indices.contains($0.index) }
        guard !picked.isEmpty else { throw EditError.nothingToEdit }
        var cuts: [TimeSpan] = []
        for w in picked {
            // Take the pause after the word as well, so the join does not leave a hole.
            let next = w.index + 1 < words.count ? words[w.index + 1].span.start : w.span.end
            let gap = next - w.span.end
            let end = gap.ticks > 0 && gap.seconds < 0.6 ? next : w.span.end
            cuts.append(TimeSpan(w.span.start.snapped(toFPS: canvas.fps), end.snapped(toFPS: canvas.fps)))
        }
        removeRanges(cuts)
    }

    // MARK: Captions

    /// Rebuilds the caption track from the transcript using `captionStyle`.
    @discardableResult
    public mutating func generateCaptions() throws -> Int {
        let words = timelineWords
        guard !words.isEmpty else { throw EditError.invalid("There is no transcribed speech to caption yet.") }
        var groups: [[TimelineWord]] = []
        for w in words {
            if let last = groups.last?.last, groups[groups.count - 1].count < max(1, captionStyle.maxWords),
               (w.span.start - last.span.end).seconds < 0.5, !(last.text.last.map { ".?!".contains($0) } ?? false) {
                groups[groups.count - 1].append(w)
            } else { groups.append([w]) }
        }
        var clips: [Clip] = []
        for (i, g) in groups.enumerated() {
            let start = max(g[0].span.start, clips.last?.end ?? .zero)
            var end = g[g.count - 1].span.end
            if i + 1 < groups.count {
                let next = groups[i + 1][0].span.start
                // Bridge tiny gaps so captions do not flicker.
                if (next - end).seconds < 0.3 { end = next }
                end = min(end, next)
            }
            guard end > start else { continue }
            clips.append(Clip(content: .caption(g.map { .init(text: $0.text, start: max(.zero, $0.span.start - start), end: max(.zero, $0.span.end - start)) }), start: start, duration: end - start))
        }
        let i = tracks.firstIndex { $0.kind == .caption } ?? addTrack(.caption)
        tracks[i].clips = clips
        tracks[i].isHidden = false
        return clips.count
    }

    public var hasCaptions: Bool { tracks.contains { $0.kind == .caption && !$0.clips.isEmpty } }
    public mutating func removeCaptions() { tracks.removeAll { $0.kind == .caption } }
}
