import AppKit
import EditorCore
import EditorEngine
import SwiftUI

/// The editing screen: rail, side panel, preview, chat, and the timeline underneath.
struct EditorView: View {
    let session: EditorSession
    @Bindable var ui: EditorUI
    @AppStorage("panelWidth") private var panelWidth = 300.0
    @AppStorage("chatWidth") private var chatWidth = 360.0
    @AppStorage("timelineHeight") private var timelineHeight = 320.0

    var body: some View {
        GeometryReader { g in
            // Saved widths can be too much for a smaller window; the preview always keeps some room.
            let room = max(520, g.size.width - 46 - 10 - 280)
            let showChat = Prefs.shared.showChat
            let chat = showChat ? min(chatWidth, room - 230) : 0, side = min(panelWidth, room - chat)
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        rail
                        panel.frame(width: side).frame(maxHeight: .infinity, alignment: .top).background(Theme.panel).clipped()
                        ResizeHandle(value: $panelWidth, range: 230...460, vertical: true)
                        PreviewView(session: session, ui: ui).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    ResizeHandle(value: $timelineHeight, range: 180...max(200, g.size.height - 260), vertical: false, inverted: true)
                    VStack(spacing: 0) {
                        TimelineToolbar(session: session, ui: ui)
                        TimelineView(session: session, ui: ui)
                    }
                    .frame(height: min(timelineHeight, max(180, g.size.height - 260))).background(Theme.panel)
                }
                if showChat {
                    ResizeHandle(value: $chatWidth, range: 290...560, vertical: true, inverted: true)
                    ChatView(session: session, ui: ui).frame(width: chat).frame(maxHeight: .infinity).background(Theme.panel)
                }
            }
        }
        .overlay(alignment: .top) { Notices(session: session, ui: ui).padding(.top, 10) }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            Task { await session.importMedia(files, place: session.project.duration == .zero) }
            return !files.isEmpty
        }
    }

    private var rail: some View {
        ScrollView {
            VStack(spacing: 4) {
                ForEach(Panel.allCases, id: \.self) { p in IconButton(p.icon, p.title, on: ui.panel == p, size: 34) { ui.panel = p } }
            }
            .padding(.vertical, 8).frame(width: 46)
        }
        .scrollIndicators(.never).scrollBounceBehavior(.basedOnSize).frame(width: 46).background(Theme.panel)
        .overlay(alignment: .trailing) { Theme.line.frame(width: 1) }
    }

    @ViewBuilder private var panel: some View {
        switch ui.panel {
        case .library: LibraryPanel(session: session, ui: ui)
        case .styles: StylesPanel(session: session, ui: ui)
        case .audio: AudioPanel(session: session, ui: ui)
        case .captions: CaptionsPanel(session: session, ui: ui)
        case .text: TextPanel(session: session, ui: ui)
        case .effects: EffectsPanel(session: session, ui: ui)
        case .transcript: TranscriptPanel(session: session, ui: ui)
        case .adjust: AdjustPanel(session: session, ui: ui)
        }
    }
}

/// Title row every side panel starts with.
struct PanelHeader<Trailing: View>: View {
    var title: String
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack { Text(title).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader); Spacer(); trailing }.frame(height: 30)
    }
}
extension PanelHeader where Trailing == EmptyView { init(title: String) { self.init(title: title) { EmptyView() } } }

private struct ResizeHandle: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var vertical: Bool
    var inverted = false
    @State private var start: Double?
    var body: some View {
        Rectangle().fill(Theme.window)
            .frame(width: vertical ? 5 : nil, height: vertical ? nil : 5)
            .contentShape(Rectangle().inset(by: -2))
            .onHover { if $0 { (vertical ? NSCursor.resizeLeftRight : .resizeUpDown).push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { g in
                let from = start ?? value; start = from
                let d = vertical ? g.translation.width : g.translation.height
                value = min(max(from + (inverted ? -d : d), range.lowerBound), range.upperBound)
            }.onEnded { _ in start = nil })
            .accessibilityHidden(true)
    }
}

/// Progress, errors and finished exports, over the top of the editor.
private struct Notices: View {
    let session: EditorSession
    let ui: EditorUI
    var body: some View {
        VStack(spacing: 8) {
            if let a = session.activity { progress(a.title, a.detail, a.fraction) }
            if let f = ui.export.fraction { progress("Exporting", session.project.name, f) { ui.export.cancel() } }
            if let u = ui.export.finished {
                card {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent)
                    Text("Exported \(u.lastPathComponent)").lineLimit(1)
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([u]); ui.export.dismiss() }.buttonStyle(PillStyle())
                    IconButton("xmark", "Dismiss", size: 22) { ui.export.dismiss() }
                }
            }
            if let n = session.notice {
                card {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                    Text(n).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                    IconButton("xmark", "Dismiss", size: 22) { session.notice = nil }
                }
                .task(id: n) { try? await Task.sleep(for: .seconds(7)); if !Task.isCancelled { session.notice = nil } }
            }
        }
        .frame(maxWidth: 460).animation(.easeOut(duration: 0.15), value: session.notice)
    }
    private func progress(_ title: String, _ detail: String, _ f: Double, cancel: (() -> Void)? = nil) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Text(title).fontWeight(.semibold); Text(detail).foregroundStyle(Theme.muted).lineLimit(1)
                Spacer(minLength: 8)
                Text(f, format: .percent.precision(.fractionLength(0))).monospacedDigit().foregroundStyle(Theme.muted)
                if let cancel { IconButton("xmark", "Cancel", size: 20, action: cancel) }
            }
            ProgressView(value: min(max(f, 0), 1)).progressViewStyle(.linear).controlSize(.small)
        }
        .font(.system(size: 12)).padding(.horizontal, 14).padding(.vertical, 9)
        .background(Theme.raised, in: .rect(cornerRadius: 11)).overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(Theme.line) }.shadow(radius: 12, y: 4)
    }
    private func card(@ViewBuilder _ c: () -> some View) -> some View {
        HStack(spacing: 9, content: c).font(.system(size: 12)).padding(.horizontal, 14).padding(.vertical, 8)
            .background(Theme.raised, in: .rect(cornerRadius: 11)).overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(Theme.line) }.shadow(radius: 12, y: 4)
    }
}
