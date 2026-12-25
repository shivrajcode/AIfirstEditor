import AppKit
import EditorCore
import EditorEngine
import SwiftUI

struct RootView: View {
    @State private var w: WindowModel
    @State private var prefs = Prefs.shared
    init(w: WindowModel? = nil) { _w = State(wrappedValue: w ?? WindowModel()) }
    var body: some View {
        VStack(spacing: 0) {
            TabBar(w: w)
            Group {
                if let s = w.session { EditorView(session: s, ui: w.ui(s.id)).id(s.id) } else { HomeView(w: w) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.window).foregroundStyle(Theme.text).tint(Theme.accent)
        .background(WindowAccessor(w: w))
        .ignoresSafeArea()
        .frame(minWidth: 1080, minHeight: 640)
        .preferredColorScheme(prefs.dark ? .dark : .light)
    }
}

struct WindowAccessor: NSViewRepresentable {
    let w: WindowModel
    func makeNSView(context: Context) -> Probe { Probe(w) }
    func updateNSView(_ v: Probe, context: Context) {}
    final class Probe: NSView {
        let w: WindowModel
        init(_ w: WindowModel) { self.w = w; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        /// SwiftUI can open the first window at its smallest size and partly off the screen. A window that is fully visible is left alone.
        static func fit(_ window: NSWindow) {
            guard let area = (window.screen ?? NSScreen.main)?.visibleFrame, !area.insetBy(dx: -4, dy: -4).contains(window.frame) else { return }
            let size = CGSize(width: min(1440, area.width - 24), height: min(900, area.height - 24))
            window.setFrame(CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height), display: true)
        }
        override func viewDidMoveToWindow() {
            guard let window, w.window !== window else { return }
            w.window = window
            window.isMovableByWindowBackground = false
            DispatchQueue.main.async { Self.fit(window) }
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [w] _ in MainActor.assumeIsolated { AppModel.shared.remove(w) } }
            DispatchQueue.main.async { [w] in AppModel.shared.add(w) }
        }
    }
}

private struct TabBar: View {
    let w: WindowModel
    var body: some View {
        HStack(spacing: 4) {
            Color.clear.frame(width: 74, height: 1)
            Logo(size: 20).padding(.trailing, 6)
            tab(nil, "Home")
            ForEach(w.tabs, id: \.self) { id in
                if let s = try? ProjectStore.shared.session(id) { tab(id, s.project.name) }
            }
            IconButton("plus", "New project (⌘N)", size: 26) { w.newProject() }
            Spacer(minLength: 12)
            if let s = w.session, let ui = w.activeUI { EditorHeader(session: s, ui: ui) }
            IconButton(Prefs.shared.dark ? "sun.max" : "moon", Prefs.shared.dark ? "Light theme" : "Dark theme") { Prefs.shared.dark.toggle() }
            if let s = w.session { ChatToggle(session: s) }
        }
        .padding(.horizontal, 10).frame(height: 38).offset(y: -1)
        .background(WindowDragArea())
    }

    private func tab(_ id: UUID?, _ title: String) -> some View {
        let on = w.active == id
        return HStack(spacing: 7) {
            if let id {
                if Chats.isWorking(id) { ProgressView().controlSize(.mini) } else { Image(systemName: "film").foregroundStyle(Theme.muted) }
            } else { Image(systemName: "square.grid.2x2").foregroundStyle(Theme.muted) }
            Text(title).lineLimit(1).truncationMode(.tail).frame(maxWidth: 150, alignment: .leading).fixedSize(horizontal: true, vertical: false)
            if let id, on {
                Button { w.close(id) } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).padding(3).contentShape(.rect) }
                    .buttonStyle(.plain).foregroundStyle(Theme.muted).help("Close (⌘W)").accessibilityLabel("Close \(title)")
            }
        }
        .font(.system(size: 12)).foregroundStyle(on ? Theme.text : Theme.muted)
        .padding(.horizontal, 10).frame(height: 26)
        .background(on ? Theme.selected : .clear, in: .rect(cornerRadius: 8)).contentShape(.rect)
        .onTapGesture { w.select(id) }
        .accessibilityElement(children: .contain).accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton).accessibilityLabel(title)
    }
}

/// Shows or hides the AI chat. While it is hidden, the button shows that the AI is working or has replied.
private struct ChatToggle: View {
    let session: EditorSession
    @State private var hover = false
    var body: some View {
        let on = Prefs.shared.showChat, chats = Chats.of(session), waiting = !on && chats.unread
        let help = on ? "Hide AI chat (⌘J)" : chats.running ? "Show AI chat, still working (⌘J)" : waiting ? "Show AI chat, new reply (⌘J)" : "Show AI chat (⌘J)"
        Button { Prefs.shared.showChat.toggle() } label: {
            HStack(spacing: 6) {
                if !on && chats.running { ProgressView().controlSize(.mini).frame(width: 15) } else {
                    Image(systemName: "sidebar.right").font(.system(size: 13)).frame(width: 15)
                        .overlay(alignment: .topTrailing) { if waiting { Circle().fill(Theme.accent).frame(width: 7, height: 7).offset(x: 4, y: -4) } }
                }
                Text("AI chat").font(.system(size: 12))
            }
            .foregroundStyle(on || hover ? Theme.text : Theme.muted).padding(.horizontal, 9).frame(height: 28)
            .background(on ? Theme.selected : hover ? Theme.raised : .clear, in: .rect(cornerRadius: 8)).contentShape(.rect)
        }
        .buttonStyle(.plain).fixedSize().onHover { hover = $0 }
        .help(help).accessibilityLabel(help).accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Empty tab-bar space moves the window, like a title bar.
private struct WindowDragArea: NSViewRepresentable {
    final class V: NSView {
        override func mouseDown(with e: NSEvent) { if e.clickCount == 2 { window?.performZoom(nil) } else { window?.performDrag(with: e) } }
    }
    func makeNSView(context: Context) -> V { V() }
    func updateNSView(_ v: V, context: Context) {}
}
