import AppKit
import EditorCore
import EditorEngine
import SwiftUI

@main enum Main {
    @MainActor static func main() {
        if let out = ProcessInfo.processInfo.environment["AIFE_SNAPSHOT"] { Snapshot.run(to: URL(fileURLWithPath: out)) } else { AIFirstEditorApp.main() }
    }
}

/// Draws one screen to a PNG without showing a window, for checking the interface. See scripts/snapshot.sh.
@MainActor private enum Snapshot {
    static func run(to out: URL) {
        let env = ProcessInfo.processInfo.environment, app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Prefs.shared.dark = env["AIFE_LIGHT"] == nil
        let screen = env["AIFE_SCREEN"] ?? "home"
        Task {
            do {
                let view = try await make(screen, media: URL(fileURLWithPath: env["AIFE_MEDIA"] ?? "."))
                let size = (env["AIFE_SIZE"] ?? (screen == "settings" ? "720x620" : "1440x900")).split(separator: "x").compactMap { Double($0) }
                let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: size[0], height: size[1]), styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: Prefs.shared.dark ? .darkAqua : .aqua)
                let host = NSHostingView(rootView: view)
                window.contentView = host
                window.orderBack(nil)
                // Thumbnails, waveforms and async panels need a moment.
                try await Task.sleep(for: .seconds(Double(env["AIFE_WAIT"] ?? "") ?? 3))
                host.layoutSubtreeIfNeeded()
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw MediaError.noFrame }
                host.cacheDisplay(in: host.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: out)
                exit(0)
            } catch { FileHandle.standardError.write(Data("snapshot failed: \(error)\n".utf8)); exit(1) }
        }
        app.run()
    }

    private static func make(_ screen: String, media: URL) async throws -> AnyView {
        if screen == "settings" { return AnyView(SettingsView().background(Theme.window)) }
        let w = WindowModel()
        if screen != "home" {
            let s = w.newProject(name: "My first short")
            let files = ((try? FileManager.default.contentsOfDirectory(at: media, includingPropertiesForKeys: nil)) ?? [])
                .filter { ["podcast-clip.mp4", "lavender-field.mp4", "calm-music.m4a"].contains($0.lastPathComponent) }.sorted { $0.path > $1.path }
            for id in await s.importMedia(files, place: false) {
                guard let a = s.project.asset(id) else { continue }
                if a.name.hasPrefix("podcast") || a.kind == .audio { try s.edit("Add") { _ = try $0.append(a) } }
            }
            try s.edit("Cut") { p in
                _ = try p.split(at: MediaTime(seconds: 5)); _ = try p.split(at: MediaTime(seconds: 9))
                p.markers = [Marker(time: MediaTime(seconds: 4))]
                try p.add(Clip(content: .text(TextContent.presets[0].text), start: MediaTime(seconds: 1), duration: MediaTime(seconds: 3)), kind: .text)
            }
            try? await s.ensureTranscripts()
            try? s.edit("Captions") { _ = try $0.generateCaptions() }
            s.playback.seek(MediaTime(seconds: 2))
            let ui = w.ui(s.id), parts = screen.split(separator: ":").map(String.init)
            if let p = parts.first.flatMap(Panel.init) { ui.panel = p }
            // "adjust:video" or "adjust:text" selects a clip of that kind.
            if parts.count > 1, let k = Track.Kind(rawValue: parts[1]), let c = s.project.tracks.first(where: { $0.kind == k })?.clips.first { s.selection = [c.id] }
        }
        return AnyView(RootView(w: w))
    }
}
