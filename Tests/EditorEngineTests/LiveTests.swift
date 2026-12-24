import EditorAI
import EditorCore
import Foundation
import Testing
@testable import EditorEngine

private let env = ProcessInfo.processInfo.environment

/// These use real footage, the speech model and a signed-in AI, so they only run when asked:
///   AIFE_MEDIA=/folder/with/podcast-clip.mp4 AIFE_LIVE=claudeCLI AIFE_MODEL=haiku scripts/test.sh --filter LiveTests
@Suite(.serialized, .enabled(if: env["AIFE_MEDIA"] != nil)) @MainActor struct LiveTests {
    private func open() async -> EditorSession {
        AppFolders.root = FileManager.default.temporaryDirectory.appending(path: "aife-live")
        let s = ProjectStore.shared.create(name: "Live")
        s.language = Locale(identifier: "en-US")
        let dir = URL(fileURLWithPath: env["AIFE_MEDIA"]!)
        await s.importMedia([dir.appending(path: "podcast-clip.mp4")], place: true)
        await s.importMedia([dir.appending(path: "lavender-field.mp4"), dir.appending(path: "calm-music.m4a")], place: false)
        return s
    }

    @Test func transcribesOnDevice() async throws {
        let s = await open()
        try await s.ensureTranscripts()
        let words = s.project.timelineWords
        print("WORDS", words.map { String(format: "%@@%.2f", $0.text, $0.span.start.seconds) }.joined(separator: " "))
        #expect(words.contains { $0.text.lowercased().hasPrefix("lavender") })
        #expect(words.count > 20)
        let gaps = s.project.silences(levels: try await s.audioLevels())
        print("GAPS", gaps.map { String(format: "%.2f-%.2f", $0.start.seconds, $0.end.seconds) })
        #expect(gaps.count >= 3)
    }

    @Test(.enabled(if: env["AIFE_LIVE"] != nil)) func aiEditsTheProject() async throws {
        let p = try #require(Provider(rawValue: env["AIFE_LIVE"]!))
        let s = await open(), box = ToolBox(host: s)
        var reply = "", session: String?
        box.onActivity = { if $0.isDone { print("STEP", $0.title, $0.failed ? "FAILED" : "") } }
        let before = s.project.duration
        let r = AgentRequest(prompt: "Turn this into a reel: cut the pauses, put the lavender b-roll over the words about lavender, add quiet music, and word-by-word captions.",
                             choice: ModelChoice(provider: p, model: env["AIFE_MODEL"] ?? "", title: ""), effort: .low)
        try await Agent.run(r, box: box) { e in
            switch e { case .text(let t): reply += t; case .newParagraph: reply += "\n"; case .session(let i): session = i }
        }
        print("REPLY", reply)
        print("LENGTH", before.seconds, "->", s.project.duration.seconds, "TRACKS", s.project.tracks.map { "\($0.name):\($0.clips.count)" })
        #expect(s.project.duration < before)
        #expect(s.project.hasCaptions)
        #expect(s.project.tracks.filter { $0.kind == .video }.count == 2)
        #expect(s.project.tracks.contains { $0.kind == .audio })
        #expect(!reply.isEmpty && session != nil)
        if let out = env["AIFE_OUT"] {
            var set = ExportSettings(); set.resolution = .twoK
            let t = Date()
            try await Exporter().export(s.project, to: URL(fileURLWithPath: out), settings: set) { _ in }
            print("EXPORT", String(format: "%.1f s of 2K video in %.1f s", s.project.duration.seconds, Date().timeIntervalSince(t)))
        }
    }
}
