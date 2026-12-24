import Foundation

public enum Provider: String, Codable, CaseIterable, Sendable, Identifiable {
    /// The user's own installed command-line apps, signed in through their own login screens.
    case claudeCLI, codexCLI
    /// Direct API access with the user's key.
    case anthropic, openAI
    /// Any service that speaks the OpenAI chat format: Gemini, OpenRouter, Ollama, LM Studio and others.
    case compatible

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .claudeCLI: "Claude (Claude Code CLI)"
        case .codexCLI: "ChatGPT (Codex CLI)"
        case .anthropic: "Claude API"
        case .openAI: "OpenAI API"
        case .compatible: "Other (OpenAI-compatible)"
        }
    }
    public var usesKey: Bool { self == .anthropic || self == .openAI || self == .compatible }
}

public struct ModelChoice: Codable, Hashable, Sendable, Identifiable {
    public var provider: Provider
    /// Empty means the provider's own default.
    public var model: String
    public var title: String
    public var id: String { provider.rawValue + "/" + model }
    public init(provider: Provider, model: String, title: String) { self.provider = provider; self.model = model; self.title = title }
}

public enum Effort: String, Codable, CaseIterable, Sendable { case low, medium, high, xhigh, max }

public struct AgentRequest: Sendable {
    public var prompt: String
    public var choice: ModelChoice
    public var effort: Effort
    /// Earlier visible messages in this chat, oldest first.
    public var history: [(isUser: Bool, text: String)]
    /// Resumes a command-line agent's own conversation.
    public var sessionID: String?
    public var baseURL: String
    public var key: String?
    public init(prompt: String, choice: ModelChoice, effort: Effort, history: [(isUser: Bool, text: String)] = [], sessionID: String? = nil, baseURL: String = "", key: String? = nil) {
        self.prompt = prompt; self.choice = choice; self.effort = effort; self.history = history; self.sessionID = sessionID; self.baseURL = baseURL; self.key = key
    }
}

public enum AgentEvent: Sendable {
    /// More text for the reply.
    case text(String)
    /// The reply so far was a note between steps; what follows starts a new paragraph.
    case newParagraph
    case session(String)
}

public struct AgentError: LocalizedError, Sendable {
    public var errorDescription: String?
    public init(_ m: String) { errorDescription = m }
}

public enum Agent {
    /// Runs one request to the end. Edits happen through `box` while this runs; cancelling the task stops the agent.
    public static func run(_ r: AgentRequest, box: ToolBox, emit: @escaping @MainActor @Sendable (AgentEvent) -> Void) async throws {
        switch r.choice.provider {
        case .claudeCLI: try await CLIAgent.claude(r, box, emit)
        case .codexCLI: try await CLIAgent.codex(r, box, emit)
        case .anthropic: try await AnthropicAPI.run(r, box, emit)
        case .openAI: try await OpenAIAPI.run(r, box, emit)
        case .compatible: try await ChatAPI.run(r, box, emit)
        }
    }

    static let maxRounds = 80

    /// Tool arguments come from a model, so they are checked before use.
    static func arguments(_ s: String) -> JSON? {
        if s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [:] }
        guard let j = JSON.parse(s), case .object = j else { return nil }
        return j
    }
    static let badArguments = ToolResult(text: "Error: the arguments were not a valid JSON object. Send the call again.", isError: true)
}

// MARK: - Command-line agents

public enum CLIAgent {
    public enum Status: Sendable, Equatable { case missing, signedOut, ready }

    private static let folders: [String] = {
        let h = NSHomeDirectory()
        return ["/opt/homebrew/bin", "/usr/local/bin", "\(h)/.local/bin", "\(h)/.claude/local", "\(h)/.bun/bin", "\(h)/.npm-global/bin", "\(h)/.volta/bin", "/usr/bin", "/bin"]
    }()

    /// Apps opened from Finder do not get the shell's PATH, so look in the usual places and then ask the login shell.
    public static func find(_ name: String) async -> URL? {
        for f in folders where FileManager.default.isExecutableFile(atPath: "\(f)/\(name)") { return URL(fileURLWithPath: "\(f)/\(name)") }
        let out = try? await capture(URL(fileURLWithPath: "/bin/zsh"), ["-lic", "command -v \(name)"], timeout: 6)
        guard let line = out?.text.split(separator: "\n").last(where: { $0.hasPrefix("/") }) else { return nil }
        return FileManager.default.isExecutableFile(atPath: String(line)) ? URL(fileURLWithPath: String(line)) : nil
    }

    public static func status(_ p: Provider) async -> Status {
        guard let exe = await find(p == .claudeCLI ? "claude" : "codex") else { return .missing }
        let r = try? await capture(exe, p == .claudeCLI ? ["auth", "status"] : ["login", "status"], timeout: 15)
        return r?.code == 0 ? .ready : .signedOut
    }

    /// The models this Codex sign-in can use. An empty list just means "use the default".
    public static func codexModels() async -> [(id: String, title: String)] {
        guard let exe = await find("codex"), let r = try? await capture(exe, ["debug", "models"], timeout: 15), let j = JSON.parse(r.text) else { return [] }
        return (j["models"]?.array ?? []).filter { $0["visibility"]?.string == "list" }.compactMap { m in m["slug"]?.string.map { ($0, m["display_name"]?.string ?? $0) } }
    }

    private static func environment(_ exe: URL, _ extra: [String: String] = [:]) -> [String: String] {
        var e = ProcessInfo.processInfo.environment
        // If the editor itself was started from an agent's terminal, do not pass that session on.
        for k in e.keys where k.hasPrefix("CLAUDE_CODE") || k == "CLAUDECODE" || k.hasPrefix("CODEX_") && k != "CODEX_HOME" { e[k] = nil }
        e["PATH"] = ([exe.deletingLastPathComponent().path] + folders + ["/usr/sbin", "/sbin", e["PATH"] ?? ""]).joined(separator: ":")
        return e.merging(extra) { $1 }
    }

    /// An empty folder, so an agent has nothing but the editing tools to work with.
    private static func workspace() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appending(path: "AIFirstEditor-agent")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static func claude(_ r: AgentRequest, _ box: ToolBox, _ emit: @escaping @MainActor @Sendable (AgentEvent) -> Void) async throws {
        guard let exe = await find("claude") else { throw AgentError("Claude Code is not installed. Install it from claude.com/claude-code, or add an API key in Settings.") }
        let (url, token) = try await MCPServer.shared.open(box)
        defer { MCPServer.shared.revoke(token) }
        // The token goes in a private file rather than on the command line, where other processes could read it.
        let dir = try workspace(), config = dir.appending(path: "mcp-\(UUID().uuidString).json")
        let body: JSON = ["mcpServers": [MCPServer.name: ["type": "http", "url": .string(url.absoluteString), "headers": ["Authorization": .string("Bearer \(token)")]]]]
        guard FileManager.default.createFile(atPath: config.path, contents: body.data, attributes: [.posixPermissions: 0o600]) else { throw AgentError("The temporary folder is not writable.") }
        defer { try? FileManager.default.removeItem(at: config) }

        var args = ["-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages", "--mcp-config", config.path, "--strict-mcp-config",
                    "--tools", "", "--allowedTools", "mcp__\(MCPServer.name)", "--setting-sources", "", "--system-prompt", Prompts.system, "--effort", r.choice.model == "haiku" && r.effort == .max ? "high" : r.effort.rawValue]
        if !r.choice.model.isEmpty { args += ["--model", r.choice.model] }
        if let s = r.sessionID { args += ["--resume", s] }

        let state = Flag()
        let (code, err) = try await stream(exe, args, input: r.prompt, env: environment(exe, ["MCP_TOOL_TIMEOUT": "900000"]), cwd: dir) { line in
            guard let j = JSON.parse(line) else { return }
            switch j["type"]?.string {
            case "system": if j["subtype"]?.string == "init", let s = j["session_id"]?.string { await emit(.session(s)) }
            case "stream_event":
                let e = j["event"]
                if e?["type"]?.string == "content_block_start", e?["content_block"]?["type"]?.string == "text" { await emit(.newParagraph) }
                if e?["type"]?.string == "content_block_delta", let t = e?["delta"]?["text"]?.string { state.set("text"); await emit(.text(t)) }
            case "result":
                state.set("done")
                if j["is_error"]?.bool == true || j["subtype"]?.string != "success" { state.set("error", j["result"]?.string ?? j["subtype"]?.string ?? "Claude stopped early.") }
                else if !state.has("text"), let t = j["result"]?.string { await emit(.text(t)) }
            default: break
            }
        }
        if let m = state["error"] { throw AgentError(friendly(m, "claude")) }
        if code != 0 && !state.has("done") { throw AgentError(friendly(err, "claude")) }
    }

    static func codex(_ r: AgentRequest, _ box: ToolBox, _ emit: @escaping @MainActor @Sendable (AgentEvent) -> Void) async throws {
        guard let exe = await find("codex") else { throw AgentError("Codex is not installed. Install it from openai.com/codex, or add an API key in Settings.") }
        let (url, token) = try await MCPServer.shared.open(box)
        defer { MCPServer.shared.revoke(token) }
        let dir = try workspace(), n = "mcp_servers.\(MCPServer.name)"
        let options = [
            "--json", "--skip-git-repo-check",
            "-c", "\(n).url=\"\(url.absoluteString)\"", "-c", "\(n).bearer_token_env_var=\"AIFE_TOKEN\"",
            // Every tool here only edits the open project and can be undone, so none of them stop to ask.
            "-c", "\(n).default_tools_approval_mode=\"approve\"", "-c", "\(n).tool_timeout_sec=900",
            "-c", "sandbox_mode=\"read-only\"", "-c", "approval_policy=\"never\"",
            "-c", "model_reasoning_effort=\"\(r.effort.rawValue)\"",
            "--disable", "shell_tool",
        ] + (r.choice.model.isEmpty ? [] : ["-m", r.choice.model])
        var args = ["exec"]
        if let s = r.sessionID { args += ["resume"] + options + [s, "-"] } else { args += options + ["-"] }
        let prompt = r.sessionID == nil ? Prompts.system + "\n\nThe user's request:\n" + r.prompt : r.prompt

        let state = Flag()
        let (code, err) = try await stream(exe, args, input: prompt, env: environment(exe, ["AIFE_TOKEN": token]), cwd: dir) { line in
            guard let j = JSON.parse(line) else { return }
            switch j["type"]?.string {
            case "thread.started": if let s = j["thread_id"]?.string { await emit(.session(s)) }
            case "item.completed":
                if j["item"]?["type"]?.string == "agent_message", let t = j["item"]?["text"]?.string { await emit(.newParagraph); await emit(.text(t)) }
            case "turn.completed": state.set("done")
            case "turn.failed", "error": state.set("error", j["error"]?["message"]?.string ?? j["message"]?.string ?? "ChatGPT stopped early.")
            default: break
            }
        }
        if state.has("done") { return }
        throw AgentError(friendly(state["error"] ?? err, "codex", code))
    }

    private static func friendly(_ raw: String, _ tool: String, _ code: Int32 = 1) -> String {
        var m = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let inner = JSON.parse(m) { m = inner["error"]?["message"]?.string ?? inner["message"]?.string ?? m }
        let l = m.lowercased()
        if l.contains("login") || l.contains("log in") || l.contains("authenticat") || l.contains("401") || l.contains("unauthorized") {
            return tool == "claude" ? "Claude needs you to sign in. Open Terminal, run “claude” and sign in, then try again." : "ChatGPT needs you to sign in. Open Terminal, run “codex login”, then try again."
        }
        return m.isEmpty ? "The \(tool) command stopped unexpectedly (code \(code))." : String(m.suffix(400))
    }

    // MARK: Processes

    /// Small locked dictionary shared with a line handler.
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var d: [String: String] = [:]
        func set(_ k: String, _ v: String = "") { lock.withLock { d[k] = v } }
        func has(_ k: String) -> Bool { lock.withLock { d[k] != nil } }
        subscript(_ k: String) -> String? { lock.withLock { d[k] } }
    }

    static func capture(_ exe: URL, _ args: [String], timeout: Double) async throws -> (code: Int32, text: String) {
        let out = Flag()
        let lines = Lines()
        let r = try await withThrowingTaskGroup(of: (Int32, String)?.self) { g in
            g.addTask { try await stream(exe, args, input: "", env: environment(exe), cwd: FileManager.default.temporaryDirectory) { lines.add($0) } }
            g.addTask { try await Task.sleep(for: .seconds(timeout)); return nil }
            let first = try await g.next() ?? nil
            g.cancelAll()
            return first
        }
        guard let r else { throw AgentError("Timed out.") }
        _ = out
        return (r.0, lines.text)
    }
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock(); private var a: [String] = []
        func add(_ s: String) { lock.withLock { a.append(s) } }
        var text: String { lock.withLock { a.joined(separator: "\n") } }
    }

    /// Lines from a pipe as they arrive. `FileHandle.bytes` is avoided on purpose: it does blocking reads on one shared
    /// actor, so a quiet pipe would stall every other command the app is running.
    private static func lines(_ h: FileHandle) -> AsyncStream<String> {
        AsyncStream { c in
            nonisolated(unsafe) var rest = Data()
            h.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty {
                    h.readabilityHandler = nil
                    if !rest.isEmpty { c.yield(String(decoding: rest, as: UTF8.self)) }
                    c.finish()
                    return
                }
                rest.append(d)
                while let i = rest.firstIndex(of: 10) {
                    c.yield(String(decoding: rest[rest.startIndex..<i], as: UTF8.self))
                    rest = Data(rest[rest.index(after: i)...])
                }
            }
        }
    }

    /// Runs a command, passing each line of output on in order. Cancelling the surrounding task ends the command.
    static func stream(_ exe: URL, _ args: [String], input: String, env: [String: String], cwd: URL, _ line: @escaping @Sendable (String) async -> Void) async throws -> (Int32, String) {
        let p = Process()
        p.executableURL = exe; p.arguments = args; p.environment = env; p.currentDirectoryURL = cwd
        let i = Pipe(), o = Pipe(), e = Pipe()
        p.standardInput = i; p.standardOutput = o; p.standardError = e
        let (exits, exited) = AsyncStream<Int32>.makeStream()
        p.terminationHandler = { exited.yield($0.terminationStatus); exited.finish() }
        try p.run()
        let pid = p.processIdentifier
        let proc = p
        return try await withTaskCancellationHandler {
            async let errors: String = { var s = ""; for await l in lines(e.fileHandleForReading) { s = String((s + l + "\n").suffix(4000)) }; return s }()
            // A command that exits early closes its input; that must not take the app down with SIGPIPE.
            let w = i.fileHandleForWriting
            _ = fcntl(w.fileDescriptor, F_SETNOSIGPIPE, 1)
            // Written off to the side, because a long prompt can fill the pipe before the command starts reading.
            DispatchQueue.global().async { try? w.write(contentsOf: Data(input.utf8)); try? w.close() }
            for await l in lines(o.fileHandleForReading) { await line(l) }
            var code: Int32 = 0
            for await c in exits { code = c }
            let err = await errors
            try Task.checkCancellation()
            return (code, err)
        } onCancel: {
            if proc.isRunning { proc.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if proc.isRunning { kill(pid, SIGKILL) } }
        }
    }
}
