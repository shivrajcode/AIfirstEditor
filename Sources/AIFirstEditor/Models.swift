import AppKit
import EditorAI
import EditorCore
import EditorEngine
import Observation
import SwiftUI

/// Settings that apply to the whole app, kept in UserDefaults. API keys are in the Keychain instead.
@MainActor @Observable final class Prefs {
    static let shared = Prefs()
    @ObservationIgnored private let d = UserDefaults.standard

    var dark: Bool { didSet { d.set(dark, forKey: "dark") } }
    var model: ModelChoice { didSet { d.set(try? JSONEncoder().encode(model), forKey: "model") } }
    var effort: Effort { didSet { d.set(effort.rawValue, forKey: "effort") } }
    var baseURL: String { didSet { d.set(baseURL, forKey: "baseURL") } }
    var language: String { didSet { d.set(language, forKey: "language") } }
    var quality: PreviewQuality { didSet { d.set(quality.rawValue, forKey: "quality") } }
    /// Whether the AI chat is on screen. Hiding it only hides it: a reply in progress carries on.
    var showChat: Bool { didSet { d.set(showChat, forKey: "showChat") } }
    var musicFolder: String { didSet { d.set(musicFolder, forKey: "musicFolder") } }

    private init() {
        dark = d.object(forKey: "dark") as? Bool ?? true
        model = d.data(forKey: "model").flatMap { try? JSONDecoder().decode(ModelChoice.self, from: $0) } ?? Models.claude[1]
        effort = d.string(forKey: "effort").flatMap(Effort.init) ?? .medium
        baseURL = d.string(forKey: "baseURL") ?? ""
        language = d.string(forKey: "language") ?? ""
        quality = PreviewQuality(rawValue: d.integer(forKey: "quality")) ?? .balanced
        showChat = d.object(forKey: "showChat") as? Bool ?? true
        musicFolder = d.string(forKey: "musicFolder") ?? ""
    }
    var locale: Locale { language.isEmpty ? .current : Locale(identifier: language) }
}

/// Which AIs are connected and which models each offers.
@MainActor @Observable final class Models {
    static let shared = Models()
    enum State: Equatable { case checking, missing, signedOut, ready, failed(String) }

    static let claude: [ModelChoice] = [("fable", "Fable"), ("opus", "Opus"), ("sonnet", "Sonnet"), ("haiku", "Haiku")]
        .map { ModelChoice(provider: .claudeCLI, model: $0.0, title: "Claude " + $0.1) }
    static let chatGPT = ModelChoice(provider: .codexCLI, model: "", title: "ChatGPT")

    private(set) var state: [Provider: State] = [:]
    private(set) var catalog: [Provider: [ModelChoice]] = [.claudeCLI: claude, .codexCLI: [chatGPT]]

    var choices: [ModelChoice] { Provider.allCases.flatMap { catalog[$0] ?? [] } }
    var readyCount: Int { state.values.filter { $0 == .ready }.count }

    func refresh() async {
        await withTaskGroup(of: Void.self) { g in for p in Provider.allCases { g.addTask { await self.check(p) } } }
        // A first launch should land on something that works.
        if state[Prefs.shared.model.provider] != .ready, let first = choices.first(where: { state[$0.provider] == .ready }), UserDefaults.standard.data(forKey: "model") == nil {
            Prefs.shared.model = first
        }
    }

    func check(_ p: Provider) async {
        if state[p] == nil { state[p] = .checking }
        if !p.usesKey {
            switch await CLIAgent.status(p) { case .missing: state[p] = .missing; case .signedOut: state[p] = .signedOut; case .ready: state[p] = .ready }
            if p == .codexCLI, state[p] == .ready {
                let m = await CLIAgent.codexModels()
                catalog[p] = m.isEmpty ? [Self.chatGPT] : m.map { ModelChoice(provider: p, model: $0.id, title: $0.title) }
            }
            return
        }
        let base = Prefs.shared.baseURL
        guard UserDefaults.standard.bool(forKey: "hasKey." + p.rawValue) || p == .compatible && !base.isEmpty else { state[p] = .missing; catalog[p] = []; return }
        do {
            // Reading the Keychain can wait on a permission dialog, so it stays off the main thread.
            let key = await Self.key(p) ?? ""
            let m = try await ModelCatalog.fetch(p, key: key, baseURL: base)
            catalog[p] = m
            state[p] = m.isEmpty ? .failed("No models are available.") : .ready
        } catch { state[p] = .failed(error.localizedDescription) }
    }

    nonisolated static func key(_ p: Provider) async -> String? { await Task.detached { Keychain.read(p) }.value }

    func saveKey(_ p: Provider, _ key: String) async {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = await Task.detached { Keychain.write(p, key.isEmpty ? nil : key) }.value
        guard ok else { state[p] = .failed("The key could not be saved to the Keychain."); return }
        UserDefaults.standard.set(!key.isEmpty, forKey: "hasKey." + p.rawValue)
        state[p] = .checking
        await check(p)
    }

    /// Opens Terminal on the tool's own sign-in. The app never sees the account's password or token.
    func signIn(_ p: Provider) {
        let command = p == .claudeCLI ? "claude auth login" : "codex login"
        let f = FileManager.default.temporaryDirectory.appending(path: "Sign in to \(p == .claudeCLI ? "Claude" : "ChatGPT").command")
        let script = "#!/bin/zsh -l\n\(command)\necho\necho 'You can close this window and go back to AIFirstEditor.'\n"
        guard FileManager.default.createFile(atPath: f.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]) else { return }
        NSWorkspace.shared.open(f)
    }
}

enum Panel: String, CaseIterable {
    case library, styles, audio, captions, text, effects, transcript, adjust
    var title: String { rawValue.capitalized }
    var icon: String {
        switch self {
        case .library: "folder"
        case .styles: "movieclapper"
        case .audio: "music.note"
        case .captions: "captions.bubble"
        case .text: "textformat"
        case .effects: "sparkles"
        case .transcript: "text.quote"
        case .adjust: "slider.horizontal.3"
        }
    }
}

/// How one open project looks on screen. Not part of the document.
@MainActor @Observable final class EditorUI {
    var panel: Panel = .library
    var pointsPerSecond: Double = 40
    var snapping = true
    var ripple = true
    var showExport = false
    /// Zooms so the whole project fits. The timeline resets it once done.
    var fitRequested = true
    let export = ExportJob()
}

@MainActor @Observable final class ExportJob {
    var settings = ExportSettings()
    private(set) var fraction: Double?
    private(set) var finished: URL?
    @ObservationIgnored private var exporter: Exporter?

    func start(_ s: EditorSession, to url: URL) {
        guard fraction == nil else { return }
        let e = Exporter()
        exporter = e; fraction = 0; finished = nil
        let p = s.project, settings = settings
        s.playback.pause()
        Task {
            defer { fraction = nil; exporter = nil }
            do {
                try await e.export(p, to: url, settings: settings) { f in Task { @MainActor in if self.fraction != nil { self.fraction = f } } }
                finished = url
            } catch is CancellationError {} catch MediaError.cancelled {} catch { s.notice = error.localizedDescription }
        }
    }
    func cancel() { exporter?.cancel() }
    func dismiss() { finished = nil }
}

/// One window: its tabs and which is in front.
@MainActor @Observable final class WindowModel: Identifiable {
    let id = UUID()
    private(set) var tabs: [UUID] = []
    private(set) var active: UUID?
    var homeSection = HomeSection.dashboard
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var uis: [UUID: EditorUI] = [:]

    var session: EditorSession? { active.flatMap { try? ProjectStore.shared.session($0) } }
    func ui(_ id: UUID) -> EditorUI { if let u = uis[id] { return u }; let u = EditorUI(); uis[id] = u; return u }
    var activeUI: EditorUI? { active.map(ui) }

    func select(_ id: UUID?) {
        guard id != active else { return }
        session?.disappear()
        active = id
        if let s = session { prepare(s); s.appear() }
        if id == nil { Task { await ProjectStore.shared.refresh() } }
        AppModel.shared.rememberTabs()
    }

    private func prepare(_ s: EditorSession) { s.playback.quality = Prefs.shared.quality; s.language = Prefs.shared.locale }

    func open(_ id: UUID) {
        // One project lives in one window, so its player and undo history have a single owner.
        if let w = AppModel.shared.windows.first(where: { $0 !== self && $0.tabs.contains(id) }) { w.select(id); w.window?.makeKeyAndOrderFront(nil); return }
        do { _ = try ProjectStore.shared.session(id) } catch {
            AppModel.shared.alert("This project could not be opened", error.localizedDescription); return
        }
        if !tabs.contains(id) { tabs.append(id) }
        select(id)
    }

    @discardableResult func newProject(name: String? = nil) -> EditorSession {
        let taken = Set(ProjectStore.shared.summaries.map(\.name))
        let n = name ?? (1...).lazy.map { $0 == 1 ? "Untitled video" : "Untitled video \($0)" }.first { !taken.contains($0) }!
        let s = ProjectStore.shared.create(name: n)
        open(s.id)
        return s
    }

    func close(_ id: UUID) {
        guard let i = tabs.firstIndex(of: id) else { return }
        if ui(id).export.fraction != nil {
            guard AppModel.shared.confirm("Stop the export?", "Closing this project cancels the export that is running.", "Close Project") else { return }
            ui(id).export.cancel()
        }
        if active == id { select(tabs.count > 1 ? tabs[i == tabs.count - 1 ? i - 1 : i + 1] : nil) }
        tabs.removeAll { $0 == id }
        uis[id] = nil
        Chats.close(id)
        ProjectStore.shared.close(id)
        AppModel.shared.rememberTabs()
    }

    func closeAll() { for t in tabs { ui(t).export.cancel(); Chats.close(t); ProjectStore.shared.close(t) }; tabs = []; active = nil }
}

enum HomeSection { case dashboard, projects, styles }

@MainActor final class AppModel {
    static let shared = AppModel()
    private(set) var windows: [WindowModel] = []
    private var restored = false
    var quitting = false
    /// The window commands act on.
    var front: WindowModel? { windows.first { $0.window === NSApp.keyWindow } ?? windows.first { $0.window === NSApp.mainWindow } ?? windows.last }

    func add(_ w: WindowModel) {
        guard !windows.contains(where: { $0 === w }) else { return }
        windows.append(w)
        guard !restored else { return }
        restored = true
        for s in UserDefaults.standard.stringArray(forKey: "openTabs") ?? [] {
            if let id = UUID(uuidString: s), FileManager.default.fileExists(atPath: ProjectStore.folder(id).path) { w.open(id) }
        }
    }
    func remove(_ w: WindowModel) {
        guard !quitting else { return }
        w.closeAll(); windows.removeAll { $0 === w }; rememberTabs()
    }
    func rememberTabs() {
        guard !quitting else { return }
        UserDefaults.standard.set(windows.flatMap { w in w.tabs.filter { $0 != w.active } + [w.active].compactMap { $0 } }.map(\.uuidString), forKey: "openTabs")
    }
    func alert(_ title: String, _ detail: String) { let a = NSAlert(); a.messageText = title; a.informativeText = detail; a.runModal() }
    func confirm(_ title: String, _ detail: String, _ action: String) -> Bool {
        let a = NSAlert(); a.messageText = title; a.informativeText = detail
        a.addButton(withTitle: action); a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }

    /// Files chosen by the user; empty if cancelled.
    func pickMedia() -> [URL] {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true; p.allowedContentTypes = MediaImporter.types; p.prompt = "Add"
        return p.runModal() == .OK ? p.urls : []
    }
}
