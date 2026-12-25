import Foundation

public enum EditError: Error, LocalizedError, Equatable {
    case clipNotFound, assetNotFound, trackNotFound, nothingToEdit
    case invalid(String)
    public var errorDescription: String? {
        switch self {
        case .clipNotFound: "That clip is no longer on the timeline."
        case .assetNotFound: "That file is not in the project library."
        case .trackNotFound: "That track does not exist."
        case .nothingToEdit: "There is nothing to change there."
        case .invalid(let m): m
        }
    }
}

public enum Edge: String, Codable, Sendable { case start, end }

// MARK: - Clip slicing

extension Clip {
    /// This clip reduced to `span`, or nil when nothing usable is left. Source position and caption words follow the cut.
    public func trimmed(to span: TimeSpan) -> Clip? {
        let s = max(start, span.start), e = min(end, span.end)
        guard e > s else { return nil }
        if s == start && e == end { return self }
        var c = self
        c.start = s
        c.duration = e - s
        switch content {
        case .media(let id, let src):
            c.content = .media(assetID: id, sourceStart: src + (s - start).scaled(by: speed))
        case .caption(let words):
            let shift = s - start
            let kept = words.compactMap { w -> CaptionWord? in
                // A word belongs to the side of the cut that holds its midpoint.
                let mid = start + MediaTime(ticks: (w.start.ticks + w.end.ticks) / 2)
                guard mid >= s, mid < e else { return nil }
                return CaptionWord(text: w.text, start: max(.zero, w.start - shift), end: min(c.duration, w.end - shift))
            }
            guard !kept.isEmpty else { return nil }
            c.content = .caption(kept)
        case .text: break
        }
        if s > start { c.fadeIn = .zero; c.transition = nil }
        if e < end { c.fadeOut = .zero }
        c.fadeIn = min(c.fadeIn, c.duration)
        c.fadeOut = min(c.fadeOut, c.duration)
        return c
    }
}

extension Clip {
    /// This caption after the timeline changed underneath it: `map` gives new times, and words whose middle fails `keep` go.
    /// Edited wording and grouping survive, which rebuilding from the transcript would lose.
    fileprivate func remapped(keep: (MediaTime) -> Bool = { _ in true }, _ map: (MediaTime) -> MediaTime) -> Clip? {
        guard case .caption(let words) = content else { return self }
        let from = map(start), to = map(end)
        let kept = words.filter { keep(start + MediaTime(ticks: ($0.start.ticks + $0.end.ticks) / 2)) }
        guard to > from, !kept.isEmpty || words.isEmpty else { return nil }
        var c = self
        c.start = from
        c.duration = to - from
        c.content = .caption(kept.map {
            CaptionWord(text: $0.text, start: max(.zero, map(start + $0.start) - from), end: min(to - from, map(start + $0.end) - from))
        })
        c.fadeIn = min(c.fadeIn, c.duration); c.fadeOut = min(c.fadeOut, c.duration)
        return c
    }
}

extension Project {
    public var minimumClip: MediaTime { MediaTime(seconds: 1 / max(canvas.fps, 1)) }

    // MARK: Lookup

    /// The bottom video track. Ripple edits on it move every other track too, so overlays stay in sync.
    public var mainTrackIndex: Int? { tracks.firstIndex { $0.kind == .video } }

    public func linked(_ ids: Set<UUID>) -> Set<UUID> {
        let links = Set(ids.compactMap { clip($0)?.linkID })
        guard !links.isEmpty else { return ids }
        return ids.union(tracks.flatMap(\.clips).filter { $0.linkID.map(links.contains) ?? false }.map(\.id))
    }

    private mutating func mutate(_ id: UUID, _ body: (inout Clip) -> Void) throws {
        guard let l = location(of: id) else { throw EditError.clipNotFound }
        body(&tracks[l.track].clips[l.clip])
    }

    /// Changes appearance or sound without affecting timing.
    public mutating func update(_ ids: Set<UUID>, _ body: (inout Clip) -> Void) throws {
        guard !ids.isEmpty else { throw EditError.nothingToEdit }
        for id in ids {
            try mutate(id) { c in
                let (s, d) = (c.start, c.duration)
                body(&c)
                c.start = s; c.duration = d
            }
        }
    }

    // MARK: Tracks

    @discardableResult
    public mutating func addTrack(_ kind: Track.Kind, keep: Bool = false) -> Int {
        let n = tracks.filter { $0.kind == kind }.count
        let base = switch kind { case .video: "Video"; case .audio: "Music"; case .text: "Graphics"; case .caption: "Captions" }
        var track = Track(kind: kind, name: n == 0 ? base : "\(base) \(n + 1)")
        if keep { track.keepsWhenEmpty = true }
        // Draw order: video, then text, then captions. Audio sits last because it is not drawn.
        let rank: (Track.Kind) -> Int = { switch $0 { case .video: 0; case .text: 1; case .caption: 2; case .audio: 3 } }
        let i = tracks.firstIndex { rank($0.kind) > rank(kind) } ?? tracks.endIndex
        tracks.insert(track, at: i)
        return i
    }

    private mutating func freeTrack(_ kind: Track.Kind, for span: TimeSpan, excludingMain: Bool = false) -> Int {
        for (i, t) in tracks.enumerated() where t.kind == kind {
            if excludingMain && i == mainTrackIndex { continue }
            if !t.clips.contains(where: { $0.span.overlaps(span) }) { return i }
        }
        return addTrack(kind)
    }

    public mutating func dropEmptyTracks() {
        let main = mainTrackIndex
        tracks = tracks.enumerated().filter { !$0.element.clips.isEmpty || $0.offset == main || $0.element.keepsWhenEmpty == true }.map(\.element)
    }

    /// Restores the sorted, non-overlapping invariant. `priority` clips win: a clip they land on is pushed later
    /// (or, if they land on its second half, they snap to its end).
    private mutating func settle(_ track: Int, priority: Set<UUID> = []) {
        var clips = tracks[track].clips
        func key(_ c: Clip) -> Int64 { priority.contains(c.id) ? c.start.ticks : c.start.ticks + c.duration.ticks / 2 }
        if priority.isEmpty { clips.sort { $0.start < $1.start } } else { clips.sort { (key($0), $0.start) < (key($1), $1.start) } }
        var cursor = MediaTime.zero
        for i in clips.indices {
            clips[i].start = max(clips[i].start, cursor)
            cursor = clips[i].end
        }
        tracks[track].clips = clips
    }

    // MARK: Adding

    /// Adds a clip on `track`, or on the first free track of the right kind.
    @discardableResult
    public mutating func add(_ clip: Clip, track: Int? = nil, kind: Track.Kind, overlay: Bool = false) throws -> UUID {
        guard clip.duration.ticks > 0 else { throw EditError.invalid("A clip needs a duration above zero.") }
        var c = clip
        c.start = max(.zero, c.start)
        let i: Int
        if let track {
            guard tracks.indices.contains(track), tracks[track].kind == kind else { throw EditError.trackNotFound }
            i = track
        } else { i = freeTrack(kind, for: c.span, excludingMain: overlay) }
        tracks[i].clips.append(c)
        settle(i, priority: [c.id])
        return c.id
    }

    /// Default clip for an asset: full length for media, four seconds for a still.
    public func makeClip(_ asset: MediaAsset, at start: MediaTime, source: TimeSpan? = nil) -> Clip {
        let full = asset.kind == .image ? MediaTime(seconds: 4) : asset.duration
        let from = asset.kind == .image ? .zero : min(max(source?.start ?? .zero, .zero), full)
        var length = source?.duration ?? (full - from)
        if asset.kind != .image { length = min(length, full - from) }
        return Clip(content: .media(assetID: asset.id, sourceStart: from), start: start, duration: max(length, minimumClip))
    }

    /// Appends to the main track, or the first audio track for sound files.
    @discardableResult
    public mutating func append(_ asset: MediaAsset) throws -> UUID {
        if asset.kind == .audio { return try add(makeClip(asset, at: .zero), kind: .audio) }
        let i = mainTrackIndex ?? addTrack(.video)
        return try add(makeClip(asset, at: tracks[i].clips.last?.end ?? .zero), track: i, kind: .video)
    }

    // MARK: Cutting

    /// Splits `ids` (or every clip) at `t`. Returns the new right-hand clips.
    @discardableResult
    public mutating func split(at t: MediaTime, ids: Set<UUID>? = nil) throws -> [UUID] {
        let targets = ids.map(linked)
        var made: [UUID] = []
        var links: [UUID: UUID] = [:]
        for ti in tracks.indices {
            for ci in tracks[ti].clips.indices.reversed() {
                let c = tracks[ti].clips[ci]
                // Never leave a sliver shorter than one frame.
                guard targets?.contains(c.id) ?? true, t - c.start >= minimumClip, c.end - t >= minimumClip else { continue }
                guard let left = c.trimmed(to: TimeSpan(c.start, t)), var right = c.trimmed(to: TimeSpan(t, c.end)) else { continue }
                right.id = UUID()
                if let l = c.linkID { links[l] = links[l] ?? UUID(); right.linkID = links[l] }
                tracks[ti].clips.replaceSubrange(ci...ci, with: [left, right])
                made.append(right.id)
            }
        }
        guard !made.isEmpty else { throw EditError.invalid("The playhead is not over a clip to split.") }
        return made
    }

    public mutating func delete(_ ids: Set<UUID>, ripple: Bool) throws {
        let all = linked(ids)
        let main = mainTrackIndex
        let mainSpans = main.map { m in tracks[m].clips.filter { all.contains($0.id) }.map(\.span) } ?? []
        let before = tracks.reduce(0) { $0 + $1.clips.count }
        for i in tracks.indices { tracks[i].clips.removeAll { all.contains($0.id) } }
        guard tracks.reduce(0, { $0 + $1.clips.count }) < before else { throw EditError.clipNotFound }
        if ripple && !mainSpans.isEmpty { removeRanges(mainSpans) }
        dropEmptyTracks()
    }

    /// Cuts `ranges` out of the whole timeline and closes the gaps.
    /// Music (unlinked clips on audio tracks) is kept in one piece and shortened to the new length instead of being chopped.
    public mutating func removeRanges(_ ranges: [TimeSpan], keepMusicWhole: Bool = true) {
        let cuts = TimeSpan.merged(ranges)
        guard !cuts.isEmpty else { return }
        func map(_ t: MediaTime) -> MediaTime {
            var removed: Int64 = 0
            for c in cuts where c.start < t { removed += min(c.end, t).ticks - c.start.ticks }
            return .init(ticks: t.ticks - removed)
        }
        let hasPicture = tracks.contains { $0.kind == .video && !$0.clips.isEmpty }
        func isMusic(_ t: Track, _ c: Clip) -> Bool { keepMusicWhole && hasPicture && t.kind == .audio && c.linkID == nil }

        for ti in tracks.indices {
            var out: [Clip] = []
            for c in tracks[ti].clips where !isMusic(tracks[ti], c) {
                if tracks[ti].kind == .caption {
                    if let n = c.remapped(keep: { t in !cuts.contains { $0.contains(t) } }, map) { out.append(n) }
                    continue
                }
                var cursor = c.start
                var pieces: [TimeSpan] = []
                for cut in cuts where cut.overlaps(c.span) {
                    if cut.start > cursor { pieces.append(TimeSpan(cursor, cut.start)) }
                    cursor = max(cursor, cut.end)
                }
                if cursor < c.end { pieces.append(TimeSpan(cursor, c.end)) }
                for (n, p) in pieces.enumerated() where p.duration >= minimumClip || p == c.span {
                    guard var piece = c.trimmed(to: p) else { continue }
                    if n > 0 { piece.id = UUID() }
                    piece.start = map(p.start)
                    out.append(piece)
                }
            }
            let music = tracks[ti].clips.filter { isMusic(tracks[ti], $0) }
            tracks[ti].clips = out + music
        }
        // Music starts move with the picture; its length is capped at the new end of everything else.
        let end = tracks.flatMap { t in t.clips.filter { !isMusic(t, $0) } }.map(\.end).max() ?? .zero
        for ti in tracks.indices {
            tracks[ti].clips = tracks[ti].clips.compactMap { c in
                guard isMusic(tracks[ti], c) else { return c }
                var m = c
                m.start = map(c.start)
                return m.trimmed(to: TimeSpan(m.start, max(end, m.start)))
            }
            settle(ti)
        }
        markers = markers.compactMap { m in
            guard !cuts.contains(where: { $0.contains(m.time) }) else { return nil }
            var m = m; m.time = map(m.time); return m
        }
        dropEmptyTracks()
    }

    /// Opens `length` of empty time at `t` on every track, splitting clips that cross it. Music keeps playing.
    public mutating func insertGap(at t: MediaTime, length: MediaTime) {
        _ = try? split(at: t, ids: Set(tracks.flatMap { tr in tr.clips.filter { tr.kind != .audio || $0.linkID != nil }.map(\.id) }))
        for ti in tracks.indices {
            for ci in tracks[ti].clips.indices where tracks[ti].clips[ci].start >= t { tracks[ti].clips[ci].start += length }
        }
        for i in markers.indices where markers[i].time >= t { markers[i].time += length }
    }

    // MARK: Trimming and moving

    /// Moves one edge of a clip to `t`, limited by its source media and its neighbours.
    public mutating func trim(_ id: UUID, edge: Edge, to t: MediaTime) throws {
        guard let origin = clip(id) else { throw EditError.clipNotFound }
        for cid in linked([id]) {
            guard let l = location(of: cid) else { continue }
            let c = tracks[l.track].clips[l.clip]
            guard c.start == origin.start || c.end == origin.end || cid == id else { continue }
            let clips = tracks[l.track].clips
            var n = c
            let asset = c.assetID.flatMap { self.asset($0) }
            let bounded = asset.map { $0.kind != .image } ?? false
            switch edge {
            case .start:
                var low = l.clip > 0 ? clips[l.clip - 1].end : .zero
                if bounded { low = max(low, c.start - c.sourceStart.scaled(by: 1 / c.speed)) }
                let s = max(low, min(t, c.end - minimumClip))
                n.start = s
                n.duration = c.end - s
                if case .media(let a, let src) = c.content {
                    n.content = .media(assetID: a, sourceStart: bounded ? max(.zero, src + (s - c.start).scaled(by: c.speed)) : .zero)
                }
                if case .caption(let w) = c.content {
                    let d = s - c.start
                    n.content = .caption(w.map { .init(text: $0.text, start: max(.zero, $0.start - d), end: max(.zero, $0.end - d)) })
                }
            case .end:
                var high = l.clip + 1 < clips.count ? clips[l.clip + 1].start : MediaTime(ticks: .max / 4)
                if bounded, let a = asset { high = min(high, c.start + (a.duration - c.sourceStart).scaled(by: 1 / c.speed)) }
                n.duration = min(high, max(t, c.start + minimumClip)) - c.start
            }
            n.fadeIn = min(n.fadeIn, n.duration); n.fadeOut = min(n.fadeOut, n.duration)
            tracks[l.track].clips[l.clip] = n
        }
    }

    /// Removes the part of a clip before or after `t`.
    public mutating func trimToPlayhead(_ id: UUID, edge: Edge, at t: MediaTime, ripple: Bool) throws {
        guard let c = clip(id), let l = location(of: id) else { throw EditError.clipNotFound }
        guard t > c.start, t < c.end else { throw EditError.invalid("Move the playhead over the clip first.") }
        let cut = edge == .start ? TimeSpan(c.start, t) : TimeSpan(t, c.end)
        if ripple && l.track == mainTrackIndex { removeRanges([cut]) } else { try trim(id, edge: edge, to: t) }
    }

    /// Moves clips together by `delta`. A single clip can also change to another track of the same kind.
    public mutating func move(_ ids: Set<UUID>, by delta: MediaTime, toTrack: Int? = nil) throws {
        let all = linked(ids)
        let moving = tracks.flatMap(\.clips).filter { all.contains($0.id) }
        guard let first = moving.map(\.start).min() else { throw EditError.clipNotFound }
        let d = max(delta, .zero - first)
        for ti in tracks.indices {
            for ci in tracks[ti].clips.indices where all.contains(tracks[ti].clips[ci].id) { tracks[ti].clips[ci].start += d }
        }
        if let to = toTrack, ids.count == 1, let id = ids.first, let l = location(of: id), l.track != to,
           tracks.indices.contains(to), tracks[to].kind == tracks[l.track].kind {
            let c = tracks[l.track].clips.remove(at: l.clip)
            tracks[to].clips.append(c)
        }
        for i in tracks.indices where tracks[i].clips.contains(where: { all.contains($0.id) }) { settle(i, priority: all) }
        for i in tracks.indices { settle(i) }
    }

    @discardableResult
    public mutating func duplicate(_ ids: Set<UUID>) throws -> Set<UUID> {
        let copied = copy(ids)
        guard let end = copied.map(\.clip.end).max() else { throw EditError.clipNotFound }
        return try paste(copied, at: end)
    }

    public func copy(_ ids: Set<UUID>) -> [ClipboardClip] {
        let all = linked(ids)
        return tracks.flatMap { t in t.clips.filter { all.contains($0.id) }.map { ClipboardClip(kind: t.kind, trackID: t.id, clip: $0) } }
    }

    @discardableResult
    public mutating func paste(_ items: [ClipboardClip], at t: MediaTime) throws -> Set<UUID> {
        guard let first = items.map(\.clip.start).min() else { throw EditError.nothingToEdit }
        var links: [UUID: UUID] = [:]
        var made = Set<UUID>()
        for item in items {
            var c = item.clip
            if let a = c.assetID, asset(a) == nil { continue }
            c.id = UUID()
            c.start = t + (c.start - first)
            if let l = c.linkID { links[l] = links[l] ?? UUID(); c.linkID = links[l] }
            made.insert(try add(c, track: tracks.firstIndex { $0.id == item.trackID }, kind: item.kind))
        }
        guard !made.isEmpty else { throw EditError.assetNotFound }
        return made
    }

    /// Changes playback speed. Later clips on the same track shift so nothing overlaps or leaves a gap.
    public mutating func setSpeed(_ id: UUID, _ speed: Double) throws {
        guard speed.isFinite, (0.1...10).contains(speed) else { throw EditError.invalid("Speed must be between 0.1x and 10x.") }
        let spoken = Set(dialogueClips.map(\.id))
        for cid in linked([id]) {
            guard let l = location(of: cid) else { continue }
            var c = tracks[l.track].clips[l.clip]
            guard c.assetID != nil else { continue }
            let oldEnd = c.end, rate = c.speed / speed
            c.duration = c.duration.scaled(by: rate)
            guard c.duration >= minimumClip else { throw EditError.invalid("The clip would be shorter than one frame at that speed.") }
            c.speed = speed
            tracks[l.track].clips[l.clip] = c
            for i in tracks[l.track].clips.indices where i > l.clip { tracks[l.track].clips[i].start += c.end - oldEnd }
            guard spoken.contains(cid) else { continue }
            // Captions stay on the words they belong to.
            for ti in tracks.indices where tracks[ti].kind == .caption {
                tracks[ti].clips = tracks[ti].clips.compactMap { caption in
                    caption.remapped { t in t <= c.start ? t : t < oldEnd ? c.start + (t - c.start).scaled(by: rate) : t + (c.end - oldEnd) }
                }
            }
        }
    }

    /// Moves a video clip's sound to its own linked clip on an audio track.
    public mutating func detachAudio(_ id: UUID) throws {
        guard let c = clip(id), let a = c.assetID.flatMap({ asset($0) }), a.kind == .video, a.hasAudio, c.volume > 0
        else { throw EditError.invalid("This clip has no sound to detach.") }
        let link = c.linkID ?? UUID()
        var audio = c
        audio.id = UUID(); audio.linkID = link; audio.look = Look(); audio.transition = nil
        try mutate(id) { $0.volume = 0; $0.linkID = link }
        let i = freeTrack(.audio, for: c.span)
        try add(audio, track: i, kind: .audio)
        if tracks[i].clips.count == 1 { tracks[i].name = "Audio" }
    }

    public mutating func unlink(_ ids: Set<UUID>) throws {
        for id in linked(ids) { try mutate(id) { $0.linkID = nil } }
    }

    /// Holds a still frame at `t`: opens a gap and fills it with the already-captured image.
    public mutating func insertFreeze(of id: UUID, image: MediaAsset, at t: MediaTime, duration: MediaTime) throws {
        guard let c = clip(id), let l = location(of: id), c.span.contains(t) else { throw EditError.clipNotFound }
        let track = tracks[l.track].id
        assets.append(image)
        insertGap(at: t, length: duration)
        var still = makeClip(image, at: t)
        still.duration = duration
        still.look = c.look
        try add(still, track: tracks.firstIndex { $0.id == track }, kind: .video)
    }

    public mutating func removeAsset(_ id: UUID) {
        assets.removeAll { $0.id == id }
        transcripts[id.uuidString] = nil
        for i in tracks.indices { tracks[i].clips.removeAll { $0.assetID == id } }
        dropEmptyTracks()
    }
}

public struct ClipboardClip: Codable, Hashable, Sendable {
    public var kind: Track.Kind
    public var trackID: UUID
    public var clip: Clip
}
