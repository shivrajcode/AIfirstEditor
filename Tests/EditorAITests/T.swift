import EditorCore
import Foundation
import Testing
@testable import EditorAI

@MainActor private final class FakeHost: EditorHost {
    var project = Project(name: "Test")
    var history: [Project] = []
    var playhead = MediaTime.zero
    var selection: Set<UUID> = []
    func edit<T>(_ name: String, _ body: (inout Project) throws -> T) throws -> T {
        var p = project; let r = try body(&p); history.append(project); project = p; return r
    }
    func undo() -> Bool { guard let p = history.popLast() else { return false }; project = p; return true }
    func ensureTranscripts() async throws {}
    func audioLevels() async throws -> [UUID: AudioLevels] { [:] }
    func frameJPEG(at time: MediaTime, maxSide: Int) async throws -> Data { Data([0xFF, 0xD8, 0xFF]) }
    func freezeFrame(clip: UUID, at time: MediaTime, duration: MediaTime) async throws {}

    init() {
        func s(_ v: Double) -> MediaTime { .init(seconds: v) }
        let a = MediaAsset(name: "talk.mp4", path: "/talk.mp4", kind: .video, duration: s(20), width: 1920, height: 1080, fps: 30, hasAudio: true)
        let b = MediaAsset(name: "herbs.mp4", path: "/herbs.mp4", kind: .video, duration: s(8), width: 1920, height: 1080, fps: 30)
        project.assets = [a, b]
        _ = try! project.append(a)
        project.transcripts[a.id.uuidString] = Transcript(language: "en", words: (0..<20).map { .init(text: $0 == 3 ? "um" : "w\($0)", start: s(Double($0)), end: s(Double($0) + 0.8)) })
    }
}

@Test func schemasAreValidAndNamesUnique() {
    #expect(Set(ToolBox.specs.map(\.name)).count == ToolBox.specs.count)
    for t in ToolBox.specs {
        #expect(t.schema["type"]?.string == "object")
        let props: [String: JSON] = if case .object(let o)? = t.schema["properties"] { o } else { [:] }
        for r in t.schema["required"]?.array ?? [] { #expect(props[r.string ?? ""] != nil, "\(t.name)") }
    }
}

@Test @MainActor func toolsEditTheProject() async {
    let h = FakeHost(), b = ToolBox(host: h)
    var log: [String] = []
    b.onActivity = { if $0.isDone { log.append($0.title) } }
    #expect(await b.call("get_project", [:]).text.contains("talk.mp4"))
    #expect(await b.call("get_transcript", [:]).text.contains("um"))
    #expect(!(await b.call("remove_words", ["fillers": true])).isError)
    #expect(h.project.timelineWords.count == 19)
    #expect(!(await b.call("cut_ranges", ["ranges": [["start": 0, "end": 2]]])).isError)
    #expect(!(await b.call("set_captions", ["style": "Punch", "max_words": 2])).isError)
    #expect(h.project.hasCaptions && h.project.captionStyle.maxWords == 2)
    let broll = h.project.assets[1].id.uuidString
    #expect(!(await b.call("add_clip", ["asset_id": .string(String(broll.prefix(8))), "start": 3, "duration": 2, "layout": "top", "volume": 0])).isError)
    let o = h.project.tracks.filter { $0.kind == .video }
    #expect(o.count == 2 && o[1].clips[0].look.frame == NormRect(0, 0, 1, 0.5))
    #expect(await b.call("view_frames", ["times": [1, 2]]).jpegs.count == 2)
    #expect(!(await b.call("undo", [:])).isError)
    #expect(h.project.tracks.filter { $0.kind == .video }.count == 1)
    #expect(log.count == 8)
}

@Test @MainActor func badCallsExplainThemselvesAndChangeNothing() async {
    let h = FakeHost(), b = ToolBox(host: h), before = h.project
    let id = JSON.string(String(h.project.tracks[0].clips[0].id.uuidString.prefix(8)))
    let calls: [(String, JSON)] = [
        ("nope", [:]), ("split_clips", [:]), ("split_clips", ["time": "abc"]), ("split_clips", ["time": 999]), ("delete_clips", ["clip_ids": ["zzzzzzzz"]]),
        ("delete_clips", ["clip_ids": []]), ("cut_ranges", ["ranges": [["start": 5, "end": 1]]]), ("update_clips", ["clip_ids": [id], "opacity": 9]),
        ("update_clips", ["clip_ids": [id], "effects": [["kind": "sparkle"]]]), ("update_clips", ["clip_ids": [id], "speed": 0]), ("add_text", ["text": "  ", "start": 0]),
        ("add_clip", ["asset_id": "ffffffff"]), ("set_canvas", ["aspect": "2:3"]), ("set_captions", ["style": "Comic"]), ("trim_clip", ["clip_id": id]),
        ("remove_words", ["ranges": [["from": 5, "to": 2]]]), ("view_frames", ["times": []]),
    ]
    for (n, a) in calls {
        let r = await b.call(n, a)
        #expect(r.isError && r.text.count > 10, "\(n) \(a.text)")
    }
    #expect(h.project == before)
}

@Test @MainActor func mcpServerSpeaksTheProtocolAndRefusesStrangers() async throws {
    let h = FakeHost(), server = MCPServer()
    let (url, token) = try await server.open(ToolBox(host: h))
    func post(_ j: JSON, token: String?, origin: String? = nil, method: String = "POST") async throws -> (Int, JSON?) {
        var r = URLRequest(url: url); r.httpMethod = method
        if method == "POST" { r.httpBody = j.data }
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let origin { r.setValue(origin, forHTTPHeaderField: "Origin") }
        let (d, resp) = try await URLSession.shared.data(for: r)
        return ((resp as! HTTPURLResponse).statusCode, JSON.parse(String(decoding: d, as: UTF8.self)))
    }
    let ping: JSON = ["jsonrpc": "2.0", "id": 1, "method": "ping"]
    #expect(try await post(ping, token: nil).0 == 401)
    #expect(try await post(ping, token: "guess").0 == 401)
    #expect(try await post(ping, token: token, origin: "https://evil.example").0 == 403)
    #expect(try await post(ping, token: token, method: "GET").0 == 405)
    #expect(try await post(["jsonrpc": "2.0", "method": "notifications/initialized"], token: token).0 == 202)
    let i = try await post(["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": ["protocolVersion": "2025-03-26"]], token: token)
    #expect(i.1?["result"]?["protocolVersion"]?.string == "2025-03-26")
    let l = try await post(["jsonrpc": "2.0", "id": 2, "method": "tools/list"], token: token)
    #expect(l.1?["result"]?["tools"]?.array?.count == ToolBox.specs.count)
    let c = try await post(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "split_clips", "arguments": ["time": 5]]], token: token)
    #expect(c.1?["result"]?["isError"]?.bool == false)
    #expect(h.project.tracks[0].clips.count == 2)
    server.revoke(token)
    #expect(try await post(ping, token: token).0 == 401)
}

@Test func onlySafeAddresses() {
    #expect(throws: (any Error).self) { try HTTP.request("http://example.com/v1", headers: [:], body: nil) }
    #expect(throws: (any Error).self) { try HTTP.request("file:///etc/passwd", headers: [:], body: nil) }
    #expect((try? HTTP.request("http://localhost:11434/v1", headers: [:], body: nil)) != nil)
}

@Test func commandsStreamAndCancel() async throws {
    let r = try await CLIAgent.capture(URL(fileURLWithPath: "/bin/sh"), ["-c", "echo one; echo two; exit 3"], timeout: 5)
    #expect(r.code == 3 && r.text == "one\ntwo")
    // Quiet commands must not hold up others running at the same time.
    let start = Date()
    try await withThrowingTaskGroup(of: String.self) { g in
        for n in 0..<8 { g.addTask { try await CLIAgent.capture(URL(fileURLWithPath: "/bin/sh"), ["-c", "sleep 0.5; echo \(n)"], timeout: 5).text } }
        var got = Set<String>(); for try await x in g { got.insert(x) }
        #expect(got.count == 8)
    }
    let long = String(repeating: "x", count: 300_000)
    let echo = try await CLIAgent.stream(URL(fileURLWithPath: "/usr/bin/wc"), ["-c"], input: long, env: [:], cwd: URL(fileURLWithPath: "/")) { #expect($0.contains("300000")) }
    #expect(echo.0 == 0)
    await #expect(throws: (any Error).self) { try await CLIAgent.capture(URL(fileURLWithPath: "/bin/sleep"), ["30"], timeout: 0.5) }
    #expect(Date().timeIntervalSince(start) < 5)
}
