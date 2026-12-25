import EditorAI
import EditorCore
import EditorEngine
import SwiftUI

struct ChatView: View {
    let session: EditorSession
    let ui: EditorUI
    @FocusState private var focused: Bool
    private var chats: Chats { Chats.of(session) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(chats.chat.title).lineLimit(1).padding(.horizontal, 11).frame(height: 28)
                    .background(Theme.raised, in: Capsule()).help(chats.chat.title)
                Spacer()
                Menu {
                    ForEach(chats.chats.reversed()) { chat in
                        Button { chats.show(chat.id) } label: {
                            if chat.id == chats.current { Label(chat.title, systemImage: "checkmark") }
                            else { Text(chat.title) }
                        }
                    }
                } label: { Image(systemName: "clock.arrow.circlepath").frame(width: 26, height: 28) }
                .menuStyle(.borderlessButton).tint(Theme.muted).menuIndicator(.hidden).fixedSize()
                .help("Chat history").accessibilityLabel("Chat history")
                IconButton("plus", "New chat") { chats.newChat(); focused = true }
            }.disabled(chats.running).padding(.horizontal, 12).padding(.vertical, 10)
            if chats.chat.messages.isEmpty {
                GeometryReader { geo in
                    ScrollView {
                        VStack(spacing: 9) {
                            Logo(size: 36).padding(.bottom, 8)
                            Text("What should we make?").font(.system(size: 18, weight: .semibold))
                            Text("Describe the edit you want in your own words.")
                                .foregroundStyle(Theme.muted).multilineTextAlignment(.center).padding(.bottom, 10)
                            ForEach(["Tighten the pacing and cut the pauses", "Add captions", "Add music under my voice",
                                     "Make a 30 second vertical reel from this"], id: \.self) { title in
                                Button { suggest(title) } label: { Text(title) }.buttonStyle(SuggestionStyle())
                            }
                        }.padding(18).frame(minHeight: geo.size.height)
                    }.scrollBounceBehavior(.basedOnSize)
                }
            } else {
                Conversation(chats: chats, session: session, suggest: suggest).id(chats.current)
            }
            Composer(chats: chats, session: session, focused: $focused).padding(10)
        }.foregroundStyle(Theme.text).id(session.id)
            .onAppear { chats.unread = false }
    }

    private func suggest(_ text: String) {
        chats.draft = text
        focused = true
    }
}

private struct SuggestionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 11).padding(.vertical, 10)
            .background(configuration.isPressed ? Theme.selected : Theme.raised.opacity(0.65), in: .rect(cornerRadius: 11))
            .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(Theme.line) }
            .contentShape(.rect)
    }
}

private struct Conversation: View {
    let chats: Chats
    let session: EditorSession
    let suggest: (String) -> Void
    @State private var follow = true

    var body: some View {
        let messages = chats.chat.messages
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(messages) { message in
                        MessageRow(message: message, chats: chats, undoable: chats.canUndo(message)).equatable()
                    }
                    if !chats.running, messages.last?.problem == nil {
                        NextSteps(project: session.project, suggest: suggest)
                    }
                    Color.clear.frame(height: 1).id("end")
                }.padding(.horizontal, 15).padding(.top, 8)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height - $0.visibleRect.maxY } action: { _, gap in
                follow = gap < 60
            }
            .onChange(of: messages.last?.text) { if follow { proxy.scrollTo("end", anchor: .bottom) } }
            .onChange(of: messages.last?.activities) { if follow { proxy.scrollTo("end", anchor: .bottom) } }
            .onChange(of: chats.running) { if follow { proxy.scrollTo("end", anchor: .bottom) } }
        }
    }
}

private struct MessageRow: View, Equatable {
    let message: ChatMessage
    let chats: Chats
    let undoable: Bool
    @State private var expanded = false
    @Environment(\.openSettings) private var openSettings

    // Finished messages are immutable. Only the streaming reply and undo availability can change.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        let a = lhs.message, b = rhs.message
        return a.id == b.id && lhs.undoable == rhs.undoable && a.seconds == b.seconds &&
            (a.isUser || a.seconds != nil || (a.text == b.text && a.activities == b.activities && a.problem == b.problem))
    }

    var body: some View {
        if message.isUser {
            VStack(alignment: .leading, spacing: 5) {
                if let label = message.context { Text(label).font(.caption).foregroundStyle(Theme.muted) }
                Text(message.text).textSelection(.enabled)
            }.padding(12).background(Theme.raised, in: .rect(cornerRadius: 14))
                .padding(.leading, 24).frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if let seconds = message.seconds {
                    let label = "Worked for " + Duration.seconds(max(1, seconds.rounded())).formatted(.units(allowed: [.minutes, .seconds], width: .narrow))
                    if message.activities.isEmpty { Text(label).foregroundStyle(Theme.muted) }
                    else {
                        Button { expanded.toggle() } label: {
                            HStack {
                                Text(label)
                                Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption)
                            }
                        }.buttonStyle(.plain).foregroundStyle(Theme.muted)
                    }
                } else if chats.running {
                    SwiftUI.TimelineView(.periodic(from: chats.startedAt, by: 1)) { tick in
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Working · \(max(0, Int(tick.date.timeIntervalSince(chats.startedAt))))s").monospacedDigit()
                        }.foregroundStyle(Theme.muted)
                    }
                }
                if expanded || message.seconds == nil {
                    ForEach(message.activities) { activity in
                        HStack {
                            if activity.failed { Image(systemName: "xmark.circle").foregroundStyle(.red).accessibilityLabel("Failed") }
                            else if activity.isDone { Image(systemName: "checkmark").foregroundStyle(Theme.accent).accessibilityLabel("Done") }
                            else { ProgressView().controlSize(.mini) }
                            Text(activity.title)
                        }.font(.callout).foregroundStyle(Theme.muted)
                    }
                }
                if !message.text.isEmpty {
                    let parsed = try? AttributedString(markdown: message.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
                    Text(parsed ?? AttributedString(message.text)).lineSpacing(4).textSelection(.enabled)
                }
                if let problem = message.problem {
                    Text(problem).foregroundStyle(Theme.muted).textSelection(.enabled)
                    if ["sign in", "login", "key", "auth", "401", "403", "settings", "log in", "sign-in"].contains(where: problem.lowercased().contains) {
                        Button("Settings") { openSettings() }.buttonStyle(PillStyle())
                    }
                }
                if undoable {
                    Button { chats.undo(message) } label: { Label("Undo this edit", systemImage: "arrow.uturn.backward") }
                        .buttonStyle(PillStyle())
                }
            }
        }
    }
}

private struct NextSteps: View {
    let project: Project
    let suggest: (String) -> Void
    private struct Step { let icon, title, line: String }
    private var steps: [Step] {
        var result: [Step] = []
        let words = project.timelineWords
        if !project.hasCaptions && !project.dialogueAssetIDs.isEmpty {
            result.append(Step(icon: "captions.bubble", title: "Add captions", line: "Sync captions to the dialogue"))
        }
        if zip(words, words.dropFirst()).contains(where: { ($1.span.start - $0.span.end).seconds >= 0.45 }) {
            result.append(Step(icon: "scissors", title: "Cut the pauses", line: "Trim gaps between spoken lines"))
        }
        if project.duration > .zero {
            if !project.tracks.contains(where: { $0.kind == .audio && !$0.clips.isEmpty }) {
                result.append(Step(icon: "music.note", title: "Add music", line: "Find a backing track in the library"))
            }
            if !project.tracks.contains(where: { $0.kind == .text && !$0.clips.isEmpty }) {
                result.append(Step(icon: "textformat", title: "Add a title", line: "Introduce the opening shot"))
            }
            if project.duration.seconds > 30 {
                result.append(Step(icon: "film", title: "Make it shorter", line: "Keep the strongest 30 seconds"))
            }
        } else if !project.assets.isEmpty {
            result.append(Step(icon: "film", title: "Make a rough cut", line: "Sequence clips from the library"))
        }
        return result
    }

    var body: some View {
        let options = steps
        if !options.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                Text("Next steps").foregroundStyle(Theme.muted).padding(.vertical, 5)
                ForEach(options.prefix(3), id: \.title) { step in
                    Button { suggest(step.title + ". " + step.line + ".") } label: {
                        HStack(spacing: 10) {
                            Image(systemName: step.icon).frame(width: 29, height: 29).background(Theme.selected, in: Circle())
                            VStack(alignment: .leading, spacing: 2) {
                                Text(step.title).fontWeight(.medium)
                                Text(step.line).font(.caption).foregroundStyle(Theme.muted)
                            }
                            Spacer()
                            Image(systemName: "arrow.up.right").foregroundStyle(Theme.muted)
                        }
                    }.buttonStyle(SuggestionStyle())
                }
            }
        }
    }
}

private struct Composer: View {
    @Bindable var chats: Chats
    let session: EditorSession
    var focused: FocusState<Bool>.Binding
    @State private var omitSelection = false
    @State private var files: [UUID] = []
    @State private var importing = false
    @Environment(\.openSettings) private var openSettings

    private var provider: Provider { Prefs.shared.model.provider }
    private var ready: Bool {
        Models.shared.state[provider] == .ready && !(provider == .compatible && AddressChange.shared.busy)
    }
    private var checking: Bool { Models.shared.state[provider].map { $0 == .checking } ?? true }
    private var canSend: Bool { ready && !importing && !chats.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var assets: [MediaAsset] { files.compactMap { session.project.asset($0) } }
    private var context: (label: String, detail: String)? {
        guard !omitSelection, !session.selection.isEmpty else { return nil }
        let clips = session.selection.compactMap { session.project.clip($0) }.sorted { $0.start < $1.start }
        guard let first = clips.first, let end = clips.map(\.end).max() else { return nil }
        func name(_ clip: Clip) -> String {
            clip.assetID.flatMap { session.project.asset($0)?.name } ?? clip.text?.string ?? "Caption"
        }
        let extra = clips.count > 1 ? " +\(clips.count - 1)" : ""
        func stamp(_ time: MediaTime) -> String {
            let value = time.timecode
            return time.seconds < 3600 ? String(value.dropFirst(3).dropLast(1)) : value
        }
        let label = "\(name(first))\(extra) · \(stamp(first.start))–\(stamp(end))"
        let detail = clips.map { "\(name($0)) (clip \($0.id.uuidString), timeline \($0.start.seconds)s–\($0.end.seconds)s)" }.joined(separator: ", ")
        return (label, detail)
    }

    var body: some View {
        VStack(spacing: 8) {
            if checking {
                Text("Checking \(Prefs.shared.model.title)…").font(.callout).foregroundStyle(Theme.muted).frame(maxWidth: .infinity, alignment: .leading)
            } else if !ready {
                HStack {
                    Text("\(Prefs.shared.model.title) isn’t ready.").lineLimit(2).font(.callout).foregroundStyle(Theme.muted)
                    Spacer()
                    Button(provider.usesKey ? "Add key" : Models.shared.state[provider] == .missing ? "Install" : "Sign in") {
                        openSettings()
                    }.buttonStyle(PillStyle())
                }
            }
            VStack(spacing: 10) {
                attachments
                field
                toolbar
            }.padding(10).background(Theme.raised.opacity(0.7), in: .rect(cornerRadius: 17))
                .overlay { RoundedRectangle(cornerRadius: 17).strokeBorder(Theme.line) }
        }.onChange(of: session.selection) { omitSelection = false }
    }

    @ViewBuilder private var attachments: some View {
        if context != nil || !assets.isEmpty {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 5) {
                    if let context { chip(context.label, icon: "film") { omitSelection = true } }
                    ForEach(assets, id: \.id) { (asset: MediaAsset) in
                        chip(asset.name, icon: "paperclip") { files = files.filter { $0 != asset.id } }
                    }
                }
            }.frame(height: 25)
        }
    }

    @ViewBuilder private var field: some View {
        TextField("Message", text: $chats.draft,
                  prompt: Text("Ask AIFirstEditor to cut, caption or make something").foregroundStyle(Theme.muted), axis: .vertical)
            .lineLimit(2...7).textFieldStyle(.plain).focused(focused).padding(.horizontal, 4)
            .onKeyPress(.return, phases: .down) { press in
                if press.modifiers.contains(.shift) {
                    return NSApp.sendAction(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), to: nil, from: nil) ? .handled : .ignored
                }
                send()
                return .handled
            }.onSubmit { send() }
    }

    @ViewBuilder private var toolbar: some View {
        HStack(spacing: 3) {
            IconButton("paperclip", "Import into library") {
                let urls = AppModel.shared.pickMedia()
                guard !urls.isEmpty else { return }
                importing = true
                Task {
                    let ids = await session.importMedia(urls, place: false)
                    for id in ids where !files.contains(id) { files.append(id) }
                    importing = false
                }
            }.disabled(importing)
            Menu {
                ForEach(VideoStyle.all) { style in
                    Button { chats.draft = style.prompt; focused.wrappedValue = true } label: {
                        Label(style.name, systemImage: style.icon)
                    }
                }
            } label: { Image(systemName: "wand.and.stars").frame(width: 24, height: 28) }
            .menuStyle(.borderlessButton).tint(Theme.muted).menuIndicator(.hidden).fixedSize()
            .help("Choose a video style").accessibilityLabel("Choose a video style")
            Spacer(minLength: 0)
            ModelPicker()
            Button {
                if chats.running { chats.stop() } else { send() }
            } label: {
                Image(systemName: chats.running ? "stop.fill" : "arrow.up").fontWeight(.semibold)
                    .foregroundStyle(Theme.onStrong).frame(width: 29, height: 29).background(Theme.strong, in: Circle())
            }.buttonStyle(.plain).disabled(!chats.running && !canSend)
                .opacity(chats.running || canSend ? 1 : 0.35)
                .help(chats.running ? "Stop" : "Send").accessibilityLabel(chats.running ? "Stop" : "Send")
        }
    }

    private func chip(_ label: String, icon: String, remove: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
            Text(label).lineLimit(1).truncationMode(.middle).frame(maxWidth: 255)
            IconButton("xmark", "Remove \(label)", size: 19, action: remove)
        }.font(.caption).padding(.leading, 7).padding(.trailing, 2).frame(height: 24)
            .background(Theme.accent.opacity(0.12), in: .rect(cornerRadius: 7)).help(label)
    }

    private func send() {
        guard !chats.running, canSend else { return }
        let names = assets.map(\.name).joined(separator: ", ")
        chats.send(chats.draft + (names.isEmpty ? "" : "\n\nLibrary files: " + names), context: context)
        chats.draft = ""
        files = []
    }
}
