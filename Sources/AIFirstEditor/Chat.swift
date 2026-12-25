import EditorAI
import EditorCore
import EditorEngine
import Foundation
import Observation

struct ChatMessage: Codable, Identifiable {
    var id = UUID()
    var isUser: Bool
    var text: String
    /// What the message was about, shown on the bubble.
    var context: String?
    var activities: [ToolBox.Activity] = []
    var seconds: Double?
    var problem: String?
    var changed = false
}

struct Chat: Codable, Identifiable {
    var id = UUID()
    var title = "New chat"
    var createdAt = Date()
    var messages: [ChatMessage] = []
    /// Command-line agents keep their own memory of a conversation, one per provider.
    var sessions: [String: String] = [:]
    var lastProvider: Provider?
}

/// All chats of one project. Each project has its own, so agents can work in several projects at once.
@MainActor @Observable final class Chats {
    private static var all: [UUID: Chats] = [:]
    static func of(_ s: EditorSession) -> Chats { if let c = all[s.id] { return c }; let c = Chats(s); all[s.id] = c; return c }
    static func close(_ id: UUID) { all.removeValue(forKey: id)?.shutDown() }
    static func closeAll() { all.values.forEach { $0.shutDown() }; all = [:] }
    static func isWorking(_ id: UUID) -> Bool { all[id]?.running ?? false }

    @ObservationIgnored private let session: EditorSession
    private(set) var chats: [Chat] = [Chat()]
    private(set) var current: UUID
    private(set) var running = false
    private(set) var startedAt = Date()
    var draft = ""
    /// A reply finished while the chat was hidden.
    var unread = false
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The project as it was before each reply, so a whole reply can be undone. Kept for this run of the app only.
    private var before: [UUID: Project] = [:]

    var chat: Chat { chats.first { $0.id == current } ?? chats[0] }
    private var file: URL { ProjectStore.folder(session.id).appending(path: "chats.json") }

    private init(_ s: EditorSession) {
        session = s
        let saved = (try? Data(contentsOf: ProjectStore.folder(s.id).appending(path: "chats.json"))).flatMap { try? JSONDecoder().decode([Chat].self, from: $0) } ?? []
        let list = saved.isEmpty ? [Chat()] : saved
        chats = list
        current = list.last!.id
    }

    func newChat() {
        guard !running else { return }
        if let empty = chats.first(where: { $0.messages.isEmpty }) { current = empty.id; return }
        let c = Chat(); chats.append(c); current = c.id
    }
    func show(_ id: UUID) { if !running { current = id } }

    private func change(_ chat: UUID, _ body: (inout Chat) -> Void) { if let i = chats.firstIndex(where: { $0.id == chat }) { body(&chats[i]) } }
    private func change(_ chat: UUID, _ message: UUID, _ body: (inout ChatMessage) -> Void) {
        change(chat) { c in if let i = c.messages.firstIndex(where: { $0.id == message }) { body(&c.messages[i]) } }
    }

    func send(_ text: String, context: (label: String, detail: String)? = nil) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !running else { return }
        let prefs = Prefs.shared, choice = prefs.model, effort = prefs.effort, chatID = current
        let earlier = chat.messages.filter { !$0.text.isEmpty }.map { (isUser: $0.isUser, text: $0.text) }
        // Another provider may have spoken since; its own session would not know about that, so start it fresh with the history.
        let resume = chat.lastProvider == choice.provider ? chat.sessions[choice.provider.rawValue] : nil
        let reply = ChatMessage(isUser: false, text: "")
        change(chatID) { c in
            if c.messages.isEmpty { c.title = String(text.prefix(40)) }
            c.messages += [ChatMessage(isUser: true, text: text, context: context?.label), reply]
            c.lastProvider = choice.provider
            if resume == nil { c.sessions[choice.provider.rawValue] = nil }
        }
        let start = session.project
        before[reply.id] = start
        running = true; startedAt = Date()

        var prompt = text
        if let context { prompt = "[The user has this selected: \(context.detail)]\n\n" + prompt }
        if !choice.provider.usesKey, resume == nil, !earlier.isEmpty {
            prompt = "Earlier in this chat:\n" + earlier.suffix(12).map { ($0.isUser ? "User: " : "You: ") + $0.text }.joined(separator: "\n") + "\n\nNow:\n" + prompt
        }
        let box = ToolBox(host: session)
        box.onActivity = { [weak self] a in
            self?.change(chatID, reply.id) { m in if let i = m.activities.firstIndex(where: { $0.id == a.id }) { m.activities[i] = a } else { m.activities.append(a) } }
        }
        let request = prompt
        task = Task { [weak self] in
            var problem: String?
            do {
                let key = choice.provider.usesKey ? await Models.key(choice.provider) : nil
                try await Agent.run(AgentRequest(prompt: request, choice: choice, effort: effort, history: earlier, sessionID: resume, baseURL: prefs.baseURL, key: key), box: box) { e in
                    guard let self else { return }
                    switch e {
                    case .text(let t): self.change(chatID, reply.id) { $0.text += t }
                    case .newParagraph: self.change(chatID, reply.id) { if !$0.text.isEmpty { $0.text += "\n\n" } }
                    case .session(let s): self.change(chatID) { $0.sessions[choice.provider.rawValue] = s }
                    }
                }
            } catch is CancellationError { problem = "Stopped." } catch { problem = Task.isCancelled ? "Stopped." : error.localizedDescription }
            guard let self else { return }
            self.change(chatID, reply.id) { m in
                m.text = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
                m.problem = problem
                m.seconds = Date().timeIntervalSince(self.startedAt)
                for i in m.activities.indices where !m.activities[i].isDone { m.activities[i].isDone = true; m.activities[i].failed = true }
                m.changed = self.session.project.tracks != start.tracks || self.session.project.canvas != start.canvas || self.session.project.captionStyle != start.captionStyle
            }
            self.running = false; self.task = nil
            self.unread = !Prefs.shared.showChat
            self.save()
        }
    }

    func stop() { task?.cancel() }
    func canUndo(_ m: ChatMessage) -> Bool { m.changed && before[m.id] != nil && !running }
    func undo(_ m: ChatMessage) {
        guard let p = before[m.id] else { return }
        session.restore(p, name: "AI edit")
        before[m.id] = nil
    }

    private func save() {
        let list = chats.filter { !$0.messages.isEmpty }
        guard !list.isEmpty, FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path) else { return }
        try? JSONEncoder().encode(list).write(to: file, options: .atomic)
    }
    private func shutDown() { task?.cancel(); save() }
}

/// Starting points for common videos. Each one is just a prompt, so it works with every AI.
struct VideoStyle: Identifiable, Hashable {
    var name: String, icon: String, kind: String, line: String, prompt: String, hue: Double
    var id: String { name }
    static let kinds = ["All", "Talking", "Social", "Story", "Product"]
    static let all: [VideoStyle] = [
        .init(name: "Tight talk", icon: "person.wave.2", kind: "Talking", line: "Pauses and fillers out, clean captions", prompt: "Cut the pauses and filler words, keep the natural rhythm of the speech, and add Clean style captions.", hue: 0.48),
        .init(name: "Punchy reel", icon: "bolt", kind: "Social", line: "30 seconds, hook first, bold words", prompt: "Make a vertical reel of about 30 seconds from this. Open with the strongest line as a hook, cut everything that does not earn its place, add punch-in zooms on key phrases and One word captions.", hue: 0.04),
        .init(name: "Podcast clip", icon: "mic", kind: "Talking", line: "One complete thought, ready to post", prompt: "Find the single best self-contained moment, 30 to 60 seconds long, and cut the video down to it. Set it to 9:16, add Classic captions and a short title at the top for the first three seconds.", hue: 0.75),
        .init(name: "Explainer", icon: "lightbulb", kind: "Story", line: "Titles that follow the argument", prompt: "Turn this into a clear explainer: tighten the pacing, add a title at the start and a short on-screen label each time a new idea begins, then add Clean captions.", hue: 0.13),
        .init(name: "Day in the life", icon: "sun.max", kind: "Story", line: "Warm vlog with short cuts", prompt: "Edit this as a warm vlog: pick the liveliest moments, keep most shots between 2 and 5 seconds, add a gentle warm look and soft dissolves between scenes, and put music underneath if there is any in the library.", hue: 0.09),
        .init(name: "Montage", icon: "square.stack.3d.up", kind: "Social", line: "Fast shots over music", prompt: "Make a fast montage from the library: the best second or two of each clip, varied motion, cut to a steady rhythm over the music in the library.", hue: 0.9),
        .init(name: "Product demo", icon: "shippingbox", kind: "Product", line: "Problem, product, result", prompt: "Make a product demo: open with the problem, show the product, then the result. Add lower thirds for the key features and finish with a call-to-action title.", hue: 0.6),
        .init(name: "Split screen", icon: "rectangle.split.1x2", kind: "Social", line: "Speaker below, footage above", prompt: "Make a split-screen version: the speaker in the bottom half, and matching footage from the library in the top half while they talk.", hue: 0.33),
        .init(name: "Film look", icon: "film", kind: "Story", line: "Grain, soft contrast, slow zooms", prompt: "Give this a film look: light grain, a soft vignette, slightly faded color, and slow zoom-ins on the longer shots. Do not change the cuts.", hue: 0.55),
        .init(name: "Launch teaser", icon: "sparkles.tv", kind: "Product", line: "15 seconds of big words", prompt: "Make a 15 second launch teaser: short shots, one Big word on screen per beat, and a closing title with the product's name.", hue: 0.98),
    ]
}
