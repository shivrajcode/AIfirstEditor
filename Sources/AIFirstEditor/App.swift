import AppKit
import EditorCore
import EditorEngine
import SwiftUI

struct AIFirstEditorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene {
        WindowGroup(id: "main") { RootView() }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 1440, height: 900)
            .restorationBehavior(.disabled)
            .commands { EditorCommands() }
        Settings { SettingsView().preferredColorScheme(Prefs.shared.dark ? .dark : .light) }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private var monitor: Any?
    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        NSWindow.allowsAutomaticWindowTabbing = false
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in MainActor.assumeIsolated { Keys.handle(e) } ? nil : e }
        Task { await ProjectStore.shared.refresh() }
        Task { await Models.shared.refresh() }
    }
    func applicationDidBecomeActive(_ n: Notification) {
        // Someone may have just signed in from Terminal.
        for p in [Models.State.signedOut, .missing] { for (k, v) in Models.shared.state where v == p && !k.usesKey { Task { await Models.shared.check(k) } } }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ a: NSApplication) -> NSApplication.TerminateReply {
        let m = AppModel.shared
        let exporting = m.windows.contains { w in w.tabs.contains { w.ui($0).export.fraction != nil } }
        if exporting, !m.confirm("Quit and stop the export?", "An export is still running.", "Quit") { return .terminateCancel }
        m.quitting = true
        return .terminateNow
    }
    func applicationWillTerminate(_ n: Notification) { Chats.closeAll(); ProjectStore.shared.saveAll() }
}

/// Single-key editing shortcuts. They stay out of the way while text is being typed.
@MainActor enum Keys {
    static var isTyping: Bool { NSApp.keyWindow?.firstResponder is NSTextView }

    static func handle(_ e: NSEvent) -> Bool {
        guard !isTyping, let w = AppModel.shared.front, w.window === NSApp.keyWindow, let s = w.session, let ui = w.activeUI else { return false }
        let a = Actions(s: s, ui: ui)
        let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
        switch e.keyCode {
        case 123, 124:
            let d = e.keyCode == 123 ? -1 : 1
            if mods == .option { a.nudge(frames: d) } else if mods == .shift { s.playback.step(frames: 10 * d) } else if mods.isEmpty { s.playback.step(frames: d) } else { return false }
            return true
        case 125 where mods.isEmpty: a.jump(true); return true
        case 126 where mods.isEmpty: a.jump(false); return true
        case 51, 117: guard mods.isEmpty else { return false }; a.delete(); return true
        case 53: s.selection = []; return true
        case 115: s.playback.seek(.zero); return true
        case 119: s.playback.seek(s.project.duration); return true
        default: break
        }
        guard mods.isEmpty else { return false }
        switch e.charactersIgnoringModifiers?.lowercased() {
        case " ", "k": s.playback.toggle()
        case "s": a.split()
        case "q": a.trim(.start)
        case "w": a.trim(.end)
        case "f": a.freeze()
        case "m": a.marker()
        case "n": ui.snapping.toggle()
        case "r": ui.ripple.toggle()
        default: return false
        }
        return true
    }
}

struct EditorCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    private func act(_ body: (Actions) -> Void) { if let w = AppModel.shared.front, let s = w.session, let ui = w.activeUI { body(Actions(s: s, ui: ui)) } }
    /// Edit-menu items go to the text being typed in, otherwise to the timeline.
    private func edit(_ selector: String, _ body: (Actions) -> Void) {
        if Keys.isTyping || AppModel.shared.front?.window !== NSApp.keyWindow { NSApp.sendAction(Selector((selector)), to: nil, from: nil) } else { act(body) }
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Project") { if let w = AppModel.shared.front { w.newProject() } else { openWindow(id: "main") } }.keyboardShortcut("n")
            Button("New Window") { openWindow(id: "main") }.keyboardShortcut("n", modifiers: [.command, .shift])
            Divider()
            Button("Import Media…") { act { a in let u = AppModel.shared.pickMedia(); Task { await a.s.importMedia(u, place: a.s.project.duration == .zero) } } }.keyboardShortcut("i")
            Button("Export…") { act { $0.ui.showExport = true } }.keyboardShortcut("e")
            Divider()
            Button("Close Tab") {
                if let w = AppModel.shared.front, w.window === NSApp.keyWindow, let id = w.active { w.close(id) } else { NSApp.keyWindow?.performClose(nil) }
            }.keyboardShortcut("w")
        }
        CommandGroup(replacing: .undoRedo) {
            Button("Undo") { edit("undo:") { a in a.s.undo() } }.keyboardShortcut("z")
            Button("Redo") { edit("redo:") { a in a.s.redo() } }.keyboardShortcut("z", modifiers: [.command, .shift])
        }
        CommandGroup(replacing: .pasteboard) {
            Button("Cut") { edit("cut:") { $0.cut() } }.keyboardShortcut("x")
            Button("Copy") { edit("copy:") { $0.copy() } }.keyboardShortcut("c")
            Button("Paste") { edit("paste:") { $0.paste() } }.keyboardShortcut("v")
            Button("Select All") { edit("selectAll:") { $0.selectAll() } }.keyboardShortcut("a")
        }
        CommandMenu("Clip") {
            Button("Split at Playhead (S)") { act { $0.split() } }.keyboardShortcut("b")
            Button("Trim Start to Playhead (Q)") { act { $0.trim(.start) } }
            Button("Trim End to Playhead (W)") { act { $0.trim(.end) } }
            Button("Duplicate") { act { $0.duplicate() } }.keyboardShortcut("d")
            Button("Freeze Frame (F)") { act { $0.freeze() } }
            Button("Detach or Unlink Audio") { act { $0.toggleLink() } }.keyboardShortcut("l")
            Divider()
            Button("Add or Remove Marker (M)") { act { $0.marker() } }
            Button("Cut Pauses") { act { $0.cutPauses() } }
            Divider()
            Button("Add Video Track") { act { $0.addTrack(.video) } }.keyboardShortcut("t", modifiers: [.command, .shift])
            Button("Add Audio Track") { act { $0.addTrack(.audio) } }.keyboardShortcut("t", modifiers: [.command, .option])
            Button("Add Text Track") { act { $0.addTrack(.text) } }
            Divider()
            Button("Create Captions") { act { $0.captions() } }
        }
        CommandGroup(before: .toolbar) {
            Button(Prefs.shared.showChat ? "Hide AI Chat" : "Show AI Chat") { Prefs.shared.showChat.toggle() }.keyboardShortcut("j")
            Divider()
            Button("Zoom In") { act { $0.ui.pointsPerSecond *= 1.4 } }.keyboardShortcut("=")
            Button("Zoom Out") { act { $0.ui.pointsPerSecond /= 1.4 } }.keyboardShortcut("-")
            Button("Fit Project in Timeline") { act { $0.ui.fitRequested = true } }.keyboardShortcut("0")
            Divider()
        }
        CommandGroup(replacing: .help) { }
    }
}
