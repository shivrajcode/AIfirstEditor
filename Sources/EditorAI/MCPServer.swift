import Foundation
import Network

/// Lets command-line agents edit the open project. It listens on this Mac only, and every agent run gets its own
/// secret token that maps to one project and stops working when the run ends.
public final class MCPServer: @unchecked Sendable {
    public static let shared = MCPServer()
    public static let name = "editor"
    private let queue = DispatchQueue(label: "mcp")
    private let lock = NSLock()
    private var boxes: [String: ToolBox] = [:]
    private var starting: Task<UInt16, Error>?

    public init() {}

    /// Opens access to one project. Returns the address and the token to give the agent.
    public func open(_ box: ToolBox) async throws -> (url: URL, token: String) {
        let port = try await start()
        let token = (0..<4).map { _ in String(UInt64.random(in: .min ... .max), radix: 36) }.joined()
        lock.withLock { boxes[token] = box }
        return (URL(string: "http://127.0.0.1:\(port)/mcp")!, token)
    }
    public func revoke(_ token: String) { lock.withLock { boxes[token] = nil } }

    private func start() async throws -> UInt16 {
        let t = lock.withLock { () -> Task<UInt16, Error> in
            if let starting { return starting }
            let t = Task { try await self.listen() }
            starting = t
            return t
        }
        do { return try await t.value } catch { lock.withLock { starting = nil }; throw error }
    }

    private func listen() async throws -> UInt16 {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let l = try NWListener(using: p)
        l.newConnectionHandler = { [weak self] c in
            guard let self else { return c.cancel() }
            c.start(queue: self.queue)
            self.read(c, Data())
        }
        return try await withCheckedThrowingContinuation { done in
            nonisolated(unsafe) var waiting = true
            l.stateUpdateHandler = { s in
                guard waiting else { return }
                switch s {
                case .ready: waiting = false; done.resume(returning: l.port?.rawValue ?? 0)
                case .failed(let e): waiting = false; done.resume(throwing: e)
                default: break
                }
            }
            l.start(queue: queue)
        }
    }

    // MARK: HTTP

    private struct Request { var method = "", path = "", headers: [String: String] = [:], body = Data() }

    private func read(_ c: NWConnection, _ buffer: Data) {
        if let (r, rest) = Self.parse(buffer) {
            Task {
                let (status, body) = await self.respond(r)
                let head = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n"
                c.send(content: Data(head.utf8) + body, completion: .contentProcessed { e in
                    if e != nil { c.cancel() } else { self.queue.async { self.read(c, rest) } }
                })
            }
            return
        }
        guard buffer.count < 8 << 20 else { return c.cancel() }
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, end, e in
            if let d, !d.isEmpty { self.read(c, buffer + d) } else if end || e != nil { c.cancel() }
        }
    }

    private static func parse(_ d: Data) -> (Request, Data)? {
        guard let split = d.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: d[d.startIndex..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        var r = Request()
        let first = lines[0].split(separator: " ")
        if first.count >= 2 { r.method = String(first[0]); r.path = String(first[1]) }
        for l in lines.dropFirst() {
            guard let i = l.firstIndex(of: ":") else { continue }
            r.headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
        }
        let n = min(max(Int(r.headers["content-length"] ?? "") ?? 0, 0), 8 << 20)
        guard d.distance(from: split.upperBound, to: d.endIndex) >= n else { return nil }
        let end = d.index(split.upperBound, offsetBy: n)
        r.body = Data(d[split.upperBound..<end])
        return (r, Data(d[end...]))
    }

    private func respond(_ r: Request) async -> (String, Data) {
        // Agents never send Origin; a web page trying to reach this port always does.
        guard r.headers["origin"] == nil else { return ("403 Forbidden", Data()) }
        let token = r.headers["authorization"].flatMap { $0.hasPrefix("Bearer ") ? String($0.dropFirst(7)) : nil } ?? ""
        guard let box = lock.withLock({ boxes[token] }) else { return ("401 Unauthorized", Data()) }
        guard r.path.hasPrefix("/mcp") else { return ("404 Not Found", Data()) }
        guard r.method == "POST" else { return (r.method == "DELETE" ? "200 OK" : "405 Method Not Allowed", Data()) }
        guard let msg = try? JSONDecoder().decode(JSON.self, from: r.body) else {
            return ("400 Bad Request", (["jsonrpc": "2.0", "id": .null, "error": ["code": -32700, "message": "Invalid JSON"]] as JSON).data)
        }
        guard let id = msg["id"], id != .null else { return ("202 Accepted", Data()) }
        var out: JSON = ["jsonrpc": "2.0"]
        out["id"] = id
        switch msg["method"]?.string {
        case "initialize":
            out["result"] = ["protocolVersion": .string(msg["params"]?["protocolVersion"]?.string ?? "2025-06-18"), "capabilities": ["tools": [:]],
                             "serverInfo": ["name": "AIFirstEditor", "version": "0.1.0"]]
        case "ping": out["result"] = [:]
        case "tools/list":
            out["result"] = ["tools": .array(ToolBox.specs.map { ["name": .string($0.name), "description": .string($0.summary), "inputSchema": $0.schema, "annotations": ["readOnlyHint": .bool($0.readOnly), "openWorldHint": false]] })]
        case "tools/call":
            let res = await box.call(msg["params"]?["name"]?.string ?? "", msg["params"]?["arguments"] ?? [:])
            let images = res.jpegs.map { ["type": "image", "data": .string($0.base64EncodedString()), "mimeType": "image/jpeg"] as JSON }
            out["result"] = ["content": .array([["type": "text", "text": .string(res.text)]] + images), "isError": .bool(res.isError)]
        default: out["error"] = ["code": -32601, "message": "Method not found"]
        }
        return ("200 OK", out.data)
    }
}
