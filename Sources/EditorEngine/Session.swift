import AVFoundation
import EditorCore
import Observation
import UniformTypeIdentifiers

/// One open project: the document, its undo history, its player and autosave.
@MainActor @Observable public final class EditorSession: EditorHost, Identifiable {
    public struct Activity: Equatable { public var title: String; public var detail: String; public var fraction: Double }

    nonisolated public let id: UUID
    public private(set) var project: Project
    public var selection: Set<UUID> = []
    public private(set) var activity: Activity?
    public var notice: String?
    public private(set) var undoName: String?
    public private(set) var redoName: String?
    @ObservationIgnored public let playback = Playback()
    @ObservationIgnored public var language = Locale.current
    /// Set while the project is on screen. A background project can still be edited by an AI without holding a decoder.
    @ObservationIgnored public private(set) var isVisible = false

    @ObservationIgnored private var undoStack: [(name: String, project: Project)] = []
    @ObservationIgnored private var redoStack: [(name: String, project: Project)] = []
    @ObservationIgnored private var lastMerge: (key: String, at: Date)?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var transcribing: Task<Void, Error>?

    public var playhead: MediaTime { playback.time }

    public init(_ p: Project) { project = p; id = p.id }

    // MARK: Editing

    @discardableResult public func edit<T>(_ name: String, _ body: (inout Project) throws -> T) throws -> T {
        try edit(name, merge: nil, body)
    }

    /// Runs one undoable change. If `body` throws, nothing changes. Edits with the same `merge` key in quick
    /// succession (a slider being dragged) become a single undo step.
    @discardableResult public func edit<T>(_ name: String, merge: String?, _ body: (inout Project) throws -> T) throws -> T {
        var p = project
        let out = try body(&p)
        guard p != project else { return out }
        let merged = merge != nil && lastMerge?.key == merge && Date().timeIntervalSince(lastMerge!.at) < 1.2
        if !merged {
            undoStack.append((name, project))
            if undoStack.count > 200 { undoStack.removeFirst() }
        }
        lastMerge = merge.map { ($0, Date()) }
        redoStack.removeAll()
        commit(p)
        return out
    }

    /// For interface actions: shows a failed edit as a notice instead of throwing.
    public func attempt(_ name: String, merge: String? = nil, _ body: (inout Project) throws -> Void) {
        do { try edit(name, merge: merge, body) } catch { notice = error.localizedDescription }
    }

    private func commit(_ p: Project) {
        var p = p
        p.modifiedAt = Date()
        project = p
        let ids = Set(p.tracks.flatMap(\.clips).map(\.id))
        if !selection.isSubset(of: ids) { selection.formIntersection(ids) }
        undoName = undoStack.last?.name
        redoName = redoStack.last?.name
        if isVisible { playback.show(p) }
        scheduleSave()
    }

    @discardableResult public func undo() -> Bool {
        guard let last = undoStack.popLast() else { return false }
        redoStack.append((last.name, project))
        lastMerge = nil
        commit(keepingTranscripts(last.project))
        return true
    }

    @discardableResult public func redo() -> Bool {
        guard let last = redoStack.popLast() else { return false }
        undoStack.append((last.name, project))
        lastMerge = nil
        commit(keepingTranscripts(last.project))
        return true
    }

    /// Goes back to an earlier snapshot as one undoable step ("Undo everything this reply did").
    public func restore(_ snapshot: Project, name: String) {
        undoStack.append((name, project))
        redoStack.removeAll()
        commit(keepingTranscripts(snapshot))
    }

    /// Transcripts take time to make and are not edits, so undo never throws them away.
    private func keepingTranscripts(_ p: Project) -> Project {
        var p = p
        p.transcripts.merge(project.transcripts) { a, _ in a }
        return p
    }

    // MARK: Visibility

    public func appear() { isVisible = true; playback.show(project, force: true) }
    public func disappear() { isVisible = false; playback.suspend(); saveNow() }

    // MARK: Media

    /// Adds files to the library, and to the timeline when `place` is set. Reports files it cannot read and keeps the rest.
    @discardableResult public func importMedia(_ urls: [URL], place: Bool) async -> [UUID] {
        var ids: [UUID] = [], bad: [String] = []
        for u in urls {
            if let known = project.assets.first(where: { $0.path == u.path }) { ids.append(known.id); if place { attempt("Add clip") { try $0.append(known) } }; continue }
            do {
                let a = try await MediaImporter.probe(u)
                try edit("Import \(a.name)") { p in
                    if !p.assets.contains(where: { $0.kind == .video }), a.kind == .video, p.duration == .zero {
                        // The first video sets the frame rate; the shape stays whatever the user picked.
                        p.canvas.fps = [23.976, 24, 25, 29.97, 30, 50, 59.94, 60].min { abs($0 - a.fps) < abs($1 - a.fps) } ?? 30
                    }
                    p.assets.append(a)
                    if place { try p.append(a) }
                }
                ids.append(a.id)
            } catch { bad.append(error.localizedDescription) }
        }
        if !bad.isEmpty { notice = bad.joined(separator: "\n") }
        return ids
    }

    public func freezeFrame(clip id: UUID, at t: MediaTime, duration: MediaTime) async throws {
        guard let c = project.clip(id), let a = c.assetID.flatMap({ project.asset($0) }), a.kind == .video else { throw EditError.invalid("Select a video clip to freeze.") }
        let m = try await MediaCache.shared.load(a.url)
        let g = AVAssetImageGenerator(asset: m.asset)
        g.appliesPreferredTrackTransform = true
        g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero
        let image = try await g.image(at: c.sourceTime(at: t).cm).image
        let file = AppFolders.make(ProjectStore.folder(self.id).appending(path: "Stills")).appending(path: "\(UUID().uuidString).png")
        try FrameGrabber.encode(image, as: .png).write(to: file)
        let still = MediaAsset(name: "Freeze \(t.clock)", path: file.path, kind: .image, duration: .zero, width: image.width, height: image.height)
        try edit("Freeze frame") { try $0.insertFreeze(of: id, image: still, at: t, duration: duration) }
    }

    public func frameJPEG(at t: MediaTime, maxSide: Int) async throws -> Data {
        try FrameGrabber.encode(try await FrameGrabber.image(project, at: t, maxSide: maxSide), as: .jpeg, quality: 0.75)
    }

    // MARK: Speech

    public func audioLevels() async throws -> [UUID: AudioLevels] {
        var out: [UUID: AudioLevels] = [:]
        for id in project.dialogueAssetIDs { if let a = project.asset(id) { out[id] = try await LevelStore.shared.levels(for: a) } }
        return out
    }

    public func ensureTranscripts() async throws {
        if let t = transcribing { return try await t.value }
        // While nothing is transcribed, dialogue means every clip with sound, so this covers new files too.
        let todo = project.assets.filter { a in
            a.hasAudio && project.transcripts[a.id.uuidString] == nil && project.tracks.contains { t in
                (t.kind == .video || t.clips.contains { $0.linkID != nil } || !project.tracks.contains { $0.kind == .video && !$0.clips.isEmpty }) && t.clips.contains { $0.assetID == a.id && $0.volume > 0 }
            }
        }
        guard !todo.isEmpty else { return }
        let task = Task { [language] in
            defer { activity = nil }
            for a in todo {
                activity = Activity(title: "Reading your words", detail: a.name, fraction: 0)
                let t = try await Transcriber.transcribe(a, language: language) { detail, f in
                    Task { @MainActor in if self.transcribing != nil { self.activity = Activity(title: "Reading your words", detail: detail, fraction: f) } }
                }
                project.transcripts[a.id.uuidString] = t
                scheduleSave()
            }
        }
        transcribing = task
        defer { transcribing = nil; activity = nil }
        try await task.value
    }

    public func report(_ a: Activity?) { activity = a }

    // MARK: Saving

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            let p = self.project
            do { try await Task.detached(priority: .utility) { try ProjectStore.write(p) }.value }
            catch { self.notice = "This project could not be saved: \(error.localizedDescription)" }
            ProjectStore.shared.noteSaved(p)
        }
    }

    public func saveNow() {
        saveTask?.cancel()
        try? ProjectStore.write(project)
        ProjectStore.shared.noteSaved(project)
    }

    public func close() {
        saveNow()
        isVisible = false
        playback.tearDown()
    }
}

/// Projects on disk. Each is a folder holding `project.json`, the previous good copy and generated files.
@MainActor @Observable public final class ProjectStore {
    public struct Summary: Identifiable, Hashable, Codable, Sendable {
        public var id: UUID, name: String, modifiedAt: Date, duration: MediaTime
        /// When the cover picture was drawn, so a card notices a new one.
        public var posterDate: Date?
        public var poster: URL { ProjectStore.folder(id).appending(path: "poster.jpg") }
    }
    public static let shared = ProjectStore()
    public private(set) var summaries: [Summary] = []
    @ObservationIgnored private var open: [UUID: EditorSession] = [:]
    @ObservationIgnored private var posters: Task<Void, Never>?

    nonisolated public static func folder(_ id: UUID) -> URL { AppFolders.projects.appending(path: id.uuidString) }

    public func refresh() async {
        let list = await Task.detached { () -> [Summary] in
            let dirs = (try? FileManager.default.contentsOfDirectory(at: AppFolders.projects, includingPropertiesForKeys: nil)) ?? []
            return dirs.compactMap { d in UUID(uuidString: d.lastPathComponent).flatMap { try? Self.read($0) }.map(Self.summary) }
        }.value
        summaries = list.sorted { $0.modifiedAt > $1.modifiedAt }
        drawPosters()
    }

    /// Draws missing or outdated cover pictures one at a time, newest project first, while Home is already usable.
    private func drawPosters() {
        guard posters == nil else { return }
        let ids = summaries.prefix(24).map(\.id)
        posters = Task(priority: .utility) {
            defer { posters = nil }
            for id in ids {
                let date = await Task.detached(priority: .utility) { () -> Date? in
                    guard Self.posterIsOld(id), let p = try? Self.read(id) else { return nil }
                    await Self.writePoster(p)
                    return Self.fileDate(id, "poster.jpg")
                }.value
                if let date, let i = summaries.firstIndex(where: { $0.id == id }) { summaries[i].posterDate = date }
            }
        }
    }
    nonisolated private static func fileDate(_ id: UUID, _ name: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: folder(id).appending(path: name).path))?[.modificationDate] as? Date
    }
    nonisolated static func posterIsOld(_ id: UUID) -> Bool {
        guard let drawn = fileDate(id, "poster.jpg") else { return true }
        return fileDate(id, "project.json").map { $0 > drawn } ?? false
    }

    nonisolated private static func summary(_ p: Project) -> Summary { .init(id: p.id, name: p.name, modifiedAt: p.modifiedAt, duration: p.duration, posterDate: fileDate(p.id, "poster.jpg")) }

    public func noteSaved(_ p: Project) {
        summaries.removeAll { $0.id == p.id }
        summaries.insert(Self.summary(p), at: 0)
    }

    public func create(name: String) -> EditorSession {
        let s = EditorSession(Project(name: name))
        open[s.id] = s
        s.saveNow()
        return s
    }

    /// The same project opened twice shares one session, so two windows can never overwrite each other.
    public func session(_ id: UUID) throws -> EditorSession {
        if let s = open[id] { return s }
        let s = EditorSession(try Self.read(id))
        open[id] = s
        return s
    }

    public func close(_ id: UUID) { open.removeValue(forKey: id)?.close() }
    public func saveAll() { open.values.forEach { $0.saveNow() } }

    public func delete(_ id: UUID) {
        open.removeValue(forKey: id)?.playback.tearDown()
        try? FileManager.default.trashItem(at: Self.folder(id), resultingItemURL: nil)
        summaries.removeAll { $0.id == id }
    }

    public func rename(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let s = try? session(id) else { return }
        s.attempt("Rename") { $0.name = name }
        s.saveNow()
    }

    nonisolated public static func write(_ p: Project) throws {
        let dir = AppFolders.make(folder(p.id)), file = dir.appending(path: "project.json"), old = dir.appending(path: "project.previous.json")
        let e = JSONEncoder(); e.outputFormatting = .sortedKeys
        let data = try e.encode(p)
        if FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.copyItem(at: file, to: old)
        }
        try data.write(to: file, options: .atomic)
    }

    /// Falls back to the previous save if the current file is damaged.
    nonisolated public static func read(_ id: UUID) throws -> Project {
        let dir = folder(id)
        do { return try JSONDecoder().decode(Project.self, from: Data(contentsOf: dir.appending(path: "project.json"))) }
        catch { return try JSONDecoder().decode(Project.self, from: Data(contentsOf: dir.appending(path: "project.previous.json"))) }
    }

    nonisolated static func writePoster(_ p: Project) async {
        guard p.duration > .zero, let i = try? await FrameGrabber.image(p, at: p.duration.scaled(by: 0.1), maxSide: 640) else { return }
        try? FrameGrabber.encode(i, as: .jpeg).write(to: folder(p.id).appending(path: "poster.jpg"), options: .atomic)
    }
}
