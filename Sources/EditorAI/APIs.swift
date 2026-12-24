import Foundation

enum HTTP {
    static func request(_ url: String, headers: [String: String], body: JSON?) throws -> URLRequest {
        guard let u = URL(string: url), let scheme = u.scheme, scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(u.host() ?? "") ) else {
            throw AgentError("The address must start with https:// (or http://localhost for a local model).")
        }
        var r = URLRequest(url: u, timeoutInterval: 600)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        if let body {
            r.httpMethod = "POST"; r.httpBody = body.data
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return r
    }

    static func explain(_ code: Int, _ body: String, _ name: String) -> AgentError {
        let j = JSON.parse(body) ?? JSON.parse(body.trimmingCharacters(in: CharacterSet(charactersIn: "[] \n")))
        let m = j?["error"]?["message"]?.string ?? j?["message"]?.string ?? String(body.prefix(300))
        switch code {
        case 401, 403: return AgentError("\(name) did not accept the API key. Check it in Settings.")
        case 429: return AgentError("\(name) says you have reached a limit. \(m)")
        case 500...: return AgentError("\(name) is having trouble right now. Try again in a moment.")
        default: return AgentError("\(name): \(m)")
        }
    }

    /// Server-sent events as parsed JSON. Retries busy responses, but only before anything has streamed.
    static func events(_ r: URLRequest, name: String, _ each: (JSON) async throws -> Void) async throws {
        for attempt in 0... {
            let (bytes, resp) = try await URLSession.shared.bytes(for: r)
            let h = resp as? HTTPURLResponse, code = h?.statusCode ?? 0
            guard code == 200 else {
                var text = ""
                for try await l in bytes.lines { text += l + "\n"; if text.count > 8000 { break } }
                if attempt < 3, code == 429 || code >= 500 {
                    let wait = h?.value(forHTTPHeaderField: "retry-after").flatMap(Double.init) ?? pow(2, Double(attempt))
                    if wait <= 20 { try await Task.sleep(for: .seconds(wait)); continue }
                }
                throw explain(code, text, name)
            }
            for try await l in bytes.lines where l.hasPrefix("data:") {
                let s = l.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if s == "[DONE]" { return }
                if let j = JSON.parse(s) { try await each(j) }
            }
            return
        }
    }

    static func models(_ url: String, headers: [String: String], name: String) async throws -> [JSON] {
        let (d, resp) = try await URLSession.shared.data(for: request(url, headers: headers, body: nil))
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw explain(code, String(decoding: d, as: UTF8.self), name) }
        return JSON.parse(String(decoding: d, as: UTF8.self))?["data"]?.array ?? []
    }
}

public enum ModelCatalog {
    /// Asks the provider which models this key can use. This also proves the key works.
    public static func fetch(_ p: Provider, key: String, baseURL: String = "") async throws -> [ModelChoice] {
        switch p {
        case .anthropic:
            return try await HTTP.models("https://api.anthropic.com/v1/models?limit=100", headers: AnthropicAPI.headers(key), name: "Claude API")
                .compactMap { m in m["id"]?.string.map { ModelChoice(provider: p, model: $0, title: m["display_name"]?.string ?? $0) } }
        case .openAI:
            let skip = ["audio", "realtime", "image", "tts", "transcribe", "embedding", "moderation", "search", "instruct", "sora"]
            return try await HTTP.models("https://api.openai.com/v1/models", headers: ["Authorization": "Bearer \(key)"], name: "OpenAI API")
                .compactMap { $0["id"]?.string }.filter { id in (id.hasPrefix("gpt-") || id.hasPrefix("o")) && !skip.contains { id.contains($0) } }.sorted(by: >)
                .map { ModelChoice(provider: p, model: $0, title: $0) }
        case .compatible:
            return try await HTTP.models(ChatAPI.base(baseURL) + "/models", headers: ChatAPI.headers(key), name: "The service")
                .compactMap { $0["id"]?.string }.map { ModelChoice(provider: p, model: $0.hasPrefix("models/") ? String($0.dropFirst(7)) : $0, title: $0.split(separator: "/").last.map(String.init) ?? $0) }
        case .claudeCLI, .codexCLI: return []
        }
    }
}

/// Anthropic Messages API.
enum AnthropicAPI {
    static func headers(_ key: String) -> [String: String] { ["x-api-key": key, "anthropic-version": "2026-10-21"] }
    private static let fallbackModels = ["claude-fable-5-2", "claude-fable-5-1", "claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5"]

    static func run(_ r: AgentRequest, _ box: ToolBox, _ emit: @escaping @MainActor @Sendable (AgentEvent) -> Void) async throws {
        guard let key = r.key, !key.isEmpty else { throw AgentError("Add a Claude API key in Settings first.") }
        var messages: [JSON] = r.history.map { ["role": $0.isUser ? "user" : "assistant", "content": .string($0.text)] }
        messages.append(["role": "user", "content": .string(r.prompt)])
        let tools = JSON.array(ToolBox.specs.map { ["name": .string($0.name), "description": .string($0.summary), "input_schema": $0.schema, "eager_input_streaming": true] })
        var h = headers(key)
        var base: JSON = ["model": .string(r.choice.model), "max_tokens": 64000, "stream": true, "system": .string(Prompts.system), "tools": tools, "cache_control": ["type": "ephemeral"]]
        if !r.choice.model.hasPrefix("claude-haiku-4") {
            base["thinking"] = ["type": "adaptive"]
            base["output_config"] = ["effort": .string(r.effort.rawValue)]
        }
        if fallbackModels.contains(r.choice.model) {
            // If a safety check declines a harmless request, the API retries it on another Claude model.
            h["anthropic-beta"] = "server-side-fallback-2026-07-01"
            base["fallbacks"] = "default"
        }

        for _ in 0..<Agent.maxRounds {
            try Task.checkCancellation()
            var body = base
            body["messages"] = .array(messages)
            var blocks: [Int: JSON] = [:], partial: [Int: String] = [:], stop: String?
            try await HTTP.events(HTTP.request("https://api.anthropic.com/v1/messages", headers: h, body: body), name: "Claude API") { e in
                let i = Int(e["index"]?.double ?? 0)
                switch e["type"]?.string {
                case "content_block_start":
                    blocks[i] = e["content_block"]
                    if e["content_block"]?["type"]?.string == "text" { await emit(.newParagraph) }
                case "content_block_delta":
                    let d = e["delta"]
                    switch d?["type"]?.string {
                    case "text_delta": blocks[i]?.append("text", d?["text"]?.string); await emit(.text(d?["text"]?.string ?? ""))
                    case "thinking_delta": blocks[i]?.append("thinking", d?["thinking"]?.string)
                    case "signature_delta": blocks[i]?.append("signature", d?["signature"]?.string)
                    case "input_json_delta": partial[i, default: ""] += d?["partial_json"]?.string ?? ""
                    default: break
                    }
                case "message_delta": stop = e["delta"]?["stop_reason"]?.string ?? stop
                case "error": throw AgentError("Claude API: \(e["error"]?["message"]?.string ?? "the reply was interrupted.")")
                default: break
                }
            }
            var calls: [(String, String, JSON?)] = []
            for i in blocks.keys.sorted() where blocks[i]?["type"]?.string == "tool_use" {
                let input = Agent.arguments(partial[i] ?? "")
                blocks[i]?["input"] = input ?? [:]
                calls.append((blocks[i]?["id"]?.string ?? "", blocks[i]?["name"]?.string ?? "", input))
            }
            switch stop {
            case "tool_use":
                messages.append(["role": "assistant", "content": .array(blocks.keys.sorted().compactMap { blocks[$0] })])
                var results: [JSON] = []
                for (id, name, input) in calls {
                    let out = if let input { await box.call(name, input) } else { Agent.badArguments }
                    let images = out.jpegs.map { ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": .string($0.base64EncodedString())]] as JSON }
                    results.append(["type": "tool_result", "tool_use_id": .string(id), "is_error": .bool(out.isError), "content": .array([["type": "text", "text": .string(out.text)]] + images)])
                }
                messages.append(["role": "user", "content": .array(results)])
            case "pause_turn": messages.append(["role": "assistant", "content": .array(blocks.keys.sorted().compactMap { blocks[$0] })])
            case "refusal": throw AgentError("Claude declined this request. Try wording it differently.")
            case "max_tokens": throw AgentError("The reply was too long and stopped early. Ask for a smaller step.")
            case nil: throw AgentError("The connection to Claude dropped. Changes made so far are kept.")
            default: return
            }
        }
        throw AgentError("Stopped after \(Agent.maxRounds) steps. Changes made so far are kept.")
    }
}

/// OpenAI Responses API.
enum OpenAIAPI {
    static func run(_ r: AgentRequest, _ box: ToolBox, _ emit: @escaping @MainActor @Sendable (AgentEvent) -> Void) async throws {
        guard let key = r.key, !key.isEmpty else { throw AgentError("Add an OpenAI API key in Settings first.") }
        var input: [JSON] = r.history.map { ["role": $0.isUser ? "user" : "assistant", "content": .string($0.text)] }
        input.append(["role": "user", "content": .string(r.prompt)])
        var base: JSON = ["model": .string(r.choice.model), "stream": true, "store": false, "instructions": .string(Prompts.system),
                          "tools": .array(ToolBox.specs.map { ["type": "function", "name": .string($0.name), "description": .string($0.summary), "parameters": $0.schema, "strict": false] })]
        if !r.choice.model.hasPrefix("gpt-4"), !r.choice.model.hasPrefix("gpt-3") {
            base["reasoning"] = ["effort": .string(r.effort.rawValue)]
            base["include"] = ["reasoning.encrypted_content"]
        }
        for _ in 0..<Agent.maxRounds {
            try Task.checkCancellation()
            var body = base
            body["input"] = .array(input)
            var items: [JSON] = [], finished = false
            try await HTTP.events(HTTP.request("https://api.openai.com/v1/responses", headers: ["Authorization": "Bearer \(key)"], body: body), name: "OpenAI API") { e in
                switch e["type"]?.string {
                case "response.output_item.added": if e["item"]?["type"]?.string == "message" { await emit(.newParagraph) }
                case "response.output_text.delta": await emit(.text(e["delta"]?.string ?? ""))
                case "response.output_item.done": if let i = e["item"] { items.append(i) }
                case "response.completed": finished = true
                case "response.incomplete": throw AgentError("The reply stopped early. Ask for a smaller step.")
                case "response.failed": throw AgentError("OpenAI API: \(e["response"]?["error"]?["message"]?.string ?? "the request failed.")")
                case "error": throw AgentError("OpenAI API: \(e["message"]?.string ?? "the request failed.")")
                default: break
                }
            }
            guard finished else { throw AgentError("The connection to OpenAI dropped. Changes made so far are kept.") }
            input += items
            let calls = items.filter { $0["type"]?.string == "function_call" }
            if calls.isEmpty { return }
            for c in calls {
                let out = if let a = Agent.arguments(c["arguments"]?.string ?? "") { await box.call(c["name"]?.string ?? "", a) } else { Agent.badArguments }
                let output: JSON = out.jpegs.isEmpty ? .string(out.text)
                    : .array([["type": "input_text", "text": .string(out.text)]] + out.jpegs.map { ["type": "input_image", "image_url": .string("data:image/jpeg;base64,\($0.base64EncodedString())")] })
                input.append(["type": "function_call_output", "call_id": c["call_id"] ?? "", "output": output])
            }
        }
        throw AgentError("Stopped after \(Agent.maxRounds) steps. Changes made so far are kept.")
    }
}

/// The OpenAI chat format that most other services and local models support.
enum ChatAPI {
    static func base(_ s: String) -> String { var s = s.trimmingCharacters(in: .whitespaces); while s.hasSuffix("/") { s.removeLast() }; return s }
    static func headers(_ key: String) -> [String: String] { key.isEmpty ? [:] : ["Authorization": "Bearer \(key)"] }

    static func run(_ r: AgentRequest, _ box: ToolBox, _ emit: @escaping @MainActor @Sendable (AgentEvent) -> Void) async throws {
        guard !r.baseURL.isEmpty else { throw AgentError("Add the service's address in Settings first.") }
        var messages: [JSON] = [["role": "system", "content": .string(Prompts.system)]] + r.history.map { ["role": $0.isUser ? "user" : "assistant", "content": .string($0.text)] }
        messages.append(["role": "user", "content": .string(r.prompt)])
        let tools = JSON.array(ToolBox.specs.map { ["type": "function", "function": ["name": .string($0.name), "description": .string($0.summary), "parameters": $0.schema]] })
        for _ in 0..<Agent.maxRounds {
            try Task.checkCancellation()
            let body: JSON = ["model": .string(r.choice.model), "stream": true, "messages": .array(messages), "tools": tools]
            var text = "", calls: [Int: JSON] = [:], started = false
            try await HTTP.events(HTTP.request(base(r.baseURL) + "/chat/completions", headers: headers(r.key ?? ""), body: body), name: "The service") { e in
                if let m = e["error"]?["message"]?.string { throw AgentError(m) }
                guard let d = e["choices"]?.array?.first?["delta"] else { return }
                if let t = d["content"]?.string, !t.isEmpty {
                    if !started { started = true; await emit(.newParagraph) }
                    text += t; await emit(.text(t))
                }
                for (n, c) in (d["tool_calls"]?.array ?? []).enumerated() {
                    let i = Int(c["index"]?.double ?? Double(n))
                    // Keep unknown fields: some services need them sent back unchanged.
                    var cur = calls[i] ?? ["type": "function", "function": ["name": "", "arguments": ""]]
                    if case .object(let o) = c { for (k, v) in o where !["index", "function"].contains(k) { cur[k] = v } }
                    var f = cur["function"] ?? [:]
                    if let v = c["function"]?["name"]?.string, !v.isEmpty { f["name"] = .string(v) }
                    if let v = c["function"]?["arguments"]?.string { f["arguments"] = .string((f["arguments"]?.string ?? "") + v) }
                    cur["function"] = f
                    calls[i] = cur
                }
            }
            if calls.isEmpty { return }
            let list = calls.keys.sorted().map { i -> JSON in var c = calls[i]!; if c["id"]?.string?.isEmpty ?? true { c["id"] = .string("call_\(UUID().uuidString.prefix(8))") }; return c }
            messages.append(["role": "assistant", "content": text.isEmpty ? .null : .string(text), "tool_calls": .array(list)])
            var images: [Data] = []
            for c in list {
                let out = if let a = Agent.arguments(c["function"]?["arguments"]?.string ?? "") { await box.call(c["function"]?["name"]?.string ?? "", a) } else { Agent.badArguments }
                messages.append(["role": "tool", "tool_call_id": c["id"]!, "content": .string(out.text)])
                images += out.jpegs
            }
            // This format has no images in tool results, so they follow as a message.
            if !images.isEmpty {
                messages.append(["role": "user", "content": .array([["type": "text", "text": "The frames you asked for:"]] + images.map { ["type": "image_url", "image_url": ["url": .string("data:image/jpeg;base64,\($0.base64EncodedString())")]] })])
            }
        }
        throw AgentError("Stopped after \(Agent.maxRounds) steps. Changes made so far are kept.")
    }
}
