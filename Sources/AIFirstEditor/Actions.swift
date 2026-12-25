import AppKit
import EditorCore
import EditorEngine

/// Editing commands shared by the toolbar, menus, keyboard and context menu.
@MainActor struct Actions {
    let s: EditorSession
    let ui: EditorUI
    private static var clipboard: [ClipboardClip] = []

    private var t: MediaTime { s.playhead }
    private var underPlayhead: Set<UUID> { s.selection.filter { s.project.clip($0)?.span.contains(t) ?? false } }
    /// The clip a single-clip command means: the selected one under the playhead, or the main video clip there.
    var target: Clip? {
        if let id = underPlayhead.first { return s.project.clip(id) }
        guard let m = s.project.mainTrackIndex else { return nil }
        return s.project.tracks[m].clips.first { $0.span.contains(t) }
    }
    var hasSelection: Bool { !s.selection.isEmpty }
    var canPaste: Bool { !Self.clipboard.isEmpty }

    func split() {
        let ids = underPlayhead
        s.attempt("Split") { try $0.split(at: t.snapped(toFPS: $0.canvas.fps), ids: ids.isEmpty ? nil : ids) }
    }
    func trim(_ edge: Edge) {
        guard let c = target else { s.notice = "Move the playhead over a clip first."; return }
        let start = c.start
        s.attempt(edge == .start ? "Trim start" : "Trim end") { try $0.trimToPlayhead(c.id, edge: edge, at: t.snapped(toFPS: $0.canvas.fps), ripple: ui.ripple) }
        if edge == .start, ui.ripple { s.playback.seek(start) }
    }
    func delete() {
        guard hasSelection else { return }
        s.attempt("Delete") { try $0.delete(s.selection, ripple: ui.ripple) }
    }
    func copy() { if hasSelection { Self.clipboard = s.project.copy(s.selection) } }
    func cut() { copy(); delete() }
    func paste() {
        guard canPaste else { return }
        var made = Set<UUID>()
        s.attempt("Paste") { made = try $0.paste(Self.clipboard, at: t) }
        if !made.isEmpty { s.selection = made }
    }
    func duplicate() {
        guard hasSelection else { return }
        var made = Set<UUID>()
        s.attempt("Duplicate") { made = try $0.duplicate(s.selection) }
        if !made.isEmpty { s.selection = made }
    }
    func selectAll() { s.selection = Set(s.project.tracks.flatMap(\.clips).map(\.id)) }

    var isLinked: Bool { s.selection.contains { s.project.clip($0)?.linkID != nil } }
    var canDetach: Bool {
        guard let c = target ?? s.selection.first.flatMap({ s.project.clip($0) }), let a = c.assetID.flatMap({ s.project.asset($0) }) else { return false }
        return a.kind == .video && a.hasAudio && c.volume > 0
    }
    func toggleLink() {
        if isLinked { s.attempt("Unlink") { try $0.unlink(s.selection) } }
        else if let c = s.selection.first.flatMap({ s.project.clip($0) }) ?? target { s.attempt("Detach audio") { try $0.detachAudio(c.id) } }
    }
    func freeze() {
        guard let c = target else { s.notice = "Move the playhead over a video clip first."; return }
        let at = t.snapped(toFPS: s.project.canvas.fps)
        Task { do { try await s.freezeFrame(clip: c.id, at: max(at, c.start), duration: MediaTime(seconds: 2)) } catch { s.notice = error.localizedDescription } }
    }
    func marker() {
        s.attempt("Marker") { p in
            if let i = p.markers.firstIndex(where: { abs($0.time.seconds - t.seconds) < 0.05 }) { p.markers.remove(at: i) }
            else { p.markers.append(Marker(time: t)); p.markers.sort { $0.time < $1.time } }
        }
    }
    /// Adds an empty row that stays until it is deleted. New picture rows go on top, new sound rows at the bottom.
    func addTrack(_ kind: Track.Kind) {
        s.attempt(kind == .audio ? "Add audio track" : kind == .text ? "Add text track" : "Add video track") { p in
            // The first video row is the main one; adding a layer above nothing should still give two rows.
            if kind == .video, p.mainTrackIndex == nil { p.addTrack(.video) }
            p.addTrack(kind, keep: true)
        }
    }
    func renameTrack(_ id: UUID) {
        guard let t = s.project.tracks.first(where: { $0.id == id }) else { return }
        let a = NSAlert(), f = NSTextField(string: t.name)
        f.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        a.messageText = "Rename track"; a.accessoryView = f
        a.addButton(withTitle: "Rename"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f
        let name = a.runModal() == .alertFirstButtonReturn ? f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        guard !name.isEmpty else { return }
        s.attempt("Rename track") { p in if let i = p.tracks.firstIndex(where: { $0.id == id }) { p.tracks[i].name = name } }
    }
    func deleteTrack(_ id: UUID) { s.attempt("Delete track") { $0.tracks.removeAll { $0.id == id } } }
    func speed(_ v: Double) {
        guard let c = s.selection.first.flatMap({ s.project.clip($0) }) ?? target else { return }
        s.attempt("Speed") { try $0.setSpeed(c.id, v) }
    }
    func nudge(frames: Int) {
        guard hasSelection else { return }
        s.attempt("Nudge", merge: "nudge") { try $0.move(s.selection, by: MediaTime(seconds: Double(frames) / $0.canvas.fps)) }
    }
    /// Jumps to the next cut, marker or end of the project.
    func jump(_ forward: Bool) {
        let p = s.project
        let points = Set(p.tracks.filter { $0.kind == .video }.flatMap { $0.clips.flatMap { [$0.start, $0.end] } } + p.markers.map(\.time) + [.zero, p.duration]).sorted()
        let slack = MediaTime(seconds: 0.02)
        if let x = forward ? points.first(where: { $0 > t + slack }) : points.last(where: { $0 < t - slack }) { s.playback.seek(x) }
    }

    func addText(_ content: TextContent) {
        var c = Clip(content: .text(content), start: t, duration: MediaTime(seconds: 3)); c.fadeIn = .zero
        s.attempt("Add text") { try $0.add(c, kind: .text) }
        if s.project.clip(c.id) != nil { s.selection = [c.id]; ui.panel = .adjust }
    }
    /// Adds a library item at the playhead: sound on an audio track, pictures over the main video.
    func place(_ a: MediaAsset, at time: MediaTime? = nil, track: Int? = nil) {
        let kind: Track.Kind = a.kind == .audio ? .audio : .video
        let c = s.project.makeClip(a, at: time ?? t)
        s.attempt("Add clip") { p in
            let empty = p.mainTrackIndex.map { p.tracks[$0].clips.isEmpty } ?? true
            if kind == .video && empty { _ = try p.append(a); return }
            try p.add(c, track: track, kind: kind, overlay: track == nil)
        }
        if s.project.clip(c.id) != nil { s.selection = [c.id] }
    }
    /// Imports files picked in Finder or dragged in, then places them.
    func importAndPlace(_ urls: [URL], at time: MediaTime? = nil, track: Int? = nil) {
        Task { for id in await s.importMedia(urls, place: false) { if let a = s.project.asset(id) { place(a, at: time, track: track) } } }
    }
    func captions() {
        Task {
            do {
                try await s.ensureTranscripts()
                try s.edit("Captions") { try $0.generateCaptions() }
            } catch { s.notice = error.localizedDescription }
        }
    }
    func cutPauses() {
        Task {
            do {
                try? await s.ensureTranscripts()
                let gaps = s.project.silences(levels: try await s.audioLevels())
                guard !gaps.isEmpty else { s.notice = "There are no long pauses to cut."; return }
                try s.edit("Cut pauses") { p in
                    let had = p.hasCaptions
                    p.removeRanges(gaps)
                    if had { _ = try? p.generateCaptions() }
                }
            } catch { s.notice = error.localizedDescription }
        }
    }
    func removeWords(_ w: Set<Int>) {
        s.attempt("Cut words") { p in
            let had = p.hasCaptions
            try p.removeWords(w)
            if had { _ = try? p.generateCaptions() }
        }
    }
}
