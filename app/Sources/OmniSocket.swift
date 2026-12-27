import Foundation

// Straight to OmniWM's IPC socket, without starting an `omniwmctl` process for every key press. Starting one costs
// about 22 ms when presses are spaced apart; a request over the socket takes under 1 ms. The protocol is documented at
// https://omniwm.app/reference/cli/protocol/.

enum OmniSocket {
    struct Request {
        let kind: String
        let payload: [String: Any]
    }

    /// The protocol version OmniWM speaks. It changes with OmniWM releases, so a refusal teaches the new one.
    private static let versionLock = NSLock()
    private static var version = 25

    private static var path: String {
        if let p = ProcessInfo.processInfo.environment["OMNIWM_SOCKET"], !p.isEmpty { return p }
        return Paths.home + "/Library/Application Support/com.barut.OmniWM/ipc.sock"
    }

    /// Send `omniwmctl` argument lists down one connection, all in one write, so OmniWM has every one of them before it
    /// draws a frame. A nil result never ran and is `omniwmctl`'s to do: a call this file doesn't translate, one OmniWM
    /// refused as malformed, or no connection. A request that was sent but not answered may have run, so it comes back
    /// as a failure, never nil.
    static func send(_ calls: [[String]]) -> [Dispatchers.Result?] {
        let requests = calls.map(translate)
        guard requests.contains(where: { $0 != nil }) else { return calls.map { _ in nil } }
        let spoken = versionLock.withLock { version }
        guard var replies = exchange(requests, version: spoken) else { return calls.map { _ in nil } }
        guard let actual = replies.lazy.compactMap({ $0 }).first(where: { $0.code == "protocol_mismatch" })?.version,
              actual != spoken else { return zip(requests, replies).map(result) }
        versionLock.withLock { version = actual }
        // Only the refused ones go again: one that got no answer may have run.
        let refused = zip(requests, replies).map { $1?.code == "protocol_mismatch" ? $0 : nil }
        if let again = exchange(refused, version: actual) {
            for i in refused.indices where refused[i] != nil { replies[i] = again[i] }
        }
        return zip(requests, replies).map(result)
    }

    private static func result(_ request: Request?, _ reply: Reply?) -> Dispatchers.Result? {
        guard request != nil else { return nil }
        guard let reply else { return Dispatchers.Result(status: 2, output: "OmniWM did not answer") }
        // Refused before it ran: the request's shape differs in this OmniWM, whose own omniwmctl knows it.
        if ["protocol_mismatch", "invalid_request", "invalid_arguments", "unauthorized"].contains(reply.code) { return nil }
        return Dispatchers.Result(status: reply.ok ? 0 : 1, output: reply.line)
    }

    // MARK: omniwmctl arguments to requests

    private static let plain: Set<String> = [
        "close-focused-window", "toggle-focused-window-floating", "toggle-fullscreen", "toggle-native-fullscreen",
        "toggle-split", "swap-split", "move-to-root", "toggle-workspace-layout", "toggle-overview", "balance-sizes",
        "move-window-up", "move-window-down", "focus-previous", "focus-window-down-or-top", "focus-window-up-or-bottom",
        "focus-monitor-previous", "focus-monitor-next", "focus-monitor-last", "move-to-workspace-up",
        "move-to-workspace-down", "switch-workspace-next", "switch-workspace-previous", "switch-workspace-back-and-forth",
        "preselect-clear",
    ]
    private static let directed: Set<String> = [
        "focus", "move", "move-column", "move-to-monitor", "swap-workspace-with-monitor", "preselect",
    ]
    private static let numbered = [
        "switch-workspace": "workspaceNumber", "switch-workspace-anywhere": "workspaceNumber", "move-to-workspace": "workspaceNumber",
        "scratchpad-assign": "scratchpadIndex", "scratchpad-toggle": "scratchpadIndex",
    ]

    /// The request `omniwmctl` would send for these arguments; nil for the ones HyprMac leaves to it.
    static func translate(_ args: [String]) -> Request? {
        guard let kind = args.first else { return nil }
        let rest = Array(args.dropFirst())
        switch kind {
        case "command": return command(rest).map { Request(kind: "command", payload: $0) }
        case "query": return query(rest).map { Request(kind: "query", payload: $0) }
        case "window" where rest.first == "mark":
            switch (rest.dropFirst().first, rest.count) {
            case ("list", 3) where rest[2] == "--json": return Request(kind: "window-mark", payload: ["name": "list"])
            case ("set", 3), ("remove", 3): return Request(kind: "window-mark", payload: ["name": rest[1], "mark": rest[2]])
            default: return nil
            }
        case "window" where rest.count == 2 && ["navigate", "focus", "toggle-floating"].contains(rest[0]):
            return Request(kind: "window", payload: ["name": rest[0], "windowId": rest[1]])
        default: return nil
        }
    }

    private static func command(_ words: [String]) -> [String: Any]? {
        let name = words.map { $0 == "prev" ? "previous" : $0 }.joined(separator: "-")
        if plain.contains(name) { return ["name": name] }
        guard let last = words.last else { return nil }
        let head = words.dropLast().joined(separator: "-")
        if directed.contains(head), ["left", "right", "up", "down"].contains(last) {
            return ["name": head, "arguments": ["direction": last]]
        }
        if let key = numbered[head], let n = Int(last) { return ["name": head, "arguments": [key: n]] }
        if words.count == 3, words[0] == "resize", ["horizontal", "vertical"].contains(words[1]), ["grow", "shrink"].contains(last) {
            return ["name": "resize", "arguments": ["axis": words[1], "operation": last]]
        }
        return nil
    }

    private static func query(_ words: [String]) -> [String: Any]? {
        guard let name = words.first, words.suffix(2) == ["--format", "json"] else { return nil }
        var selectors: [String: Any] = [:]
        var fields: [String] = []
        var options = words.dropFirst().dropLast(2)
        while let option = options.popFirst() {
            switch option {
            case "--visible", "--focused", "--current": selectors[String(option.dropFirst(2))] = true
            case "--workspace", "--app", "--bundle-id", "--fields":
                guard let value = options.popFirst() else { return nil }
                if option == "--fields" { fields = value.components(separatedBy: ",") }
                else { selectors[option == "--bundle-id" ? "bundleId" : String(option.dropFirst(2))] = value }
            default: return nil
            }
        }
        return ["name": name, "selectors": selectors, "fields": fields]
    }

    // MARK: the connection

    private struct Reply {
        let line: String
        let ok: Bool
        let code: String
        let version: Int?
    }

    /// One connection, every request in one write, then the replies by request number. Nil when nothing was sent.
    private static func exchange(_ requests: [Request?], version: Int) -> [Reply?]? {
        guard let fd = connected() else { return nil }
        defer { close(fd) }
        let token = (try? String(contentsOfFile: path + ".secret", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = Data()
        for (i, request) in requests.enumerated() {
            guard let request else { continue }
            var message: [String: Any] = ["version": version, "id": String(i), "kind": request.kind, "payload": request.payload]
            message["authorizationToken"] = token
            guard let line = try? JSONSerialization.data(withJSONObject: message) else { return nil }
            out += line + [0x0A]
        }
        var replies = [Reply?](repeating: nil, count: requests.count)
        var sent = 0
        while sent < out.count {
            let n = out.withUnsafeBytes { write(fd, $0.baseAddress! + sent, out.count - sent) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return sent == 0 ? nil : replies }
            sent += n
        }
        var waiting = requests.lazy.filter { $0 != nil }.count
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while waiting > 0 {
            let n = read(fd, &chunk, chunk.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { break }
            buffer.append(chunk, count: n)
            while let end = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<end]
                buffer.removeSubrange(buffer.startIndex...end)
                waiting -= 1
                guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let id = json["id"] as? String else { continue }
                // OmniWM can't name a request it couldn't read, but it answers in order.
                guard let i = Int(id) ?? requests.indices.first(where: { requests[$0] != nil && replies[$0] == nil }),
                      replies.indices.contains(i) else { continue }
                replies[i] = Reply(line: String(decoding: line, as: UTF8.self), ok: json["ok"] as? Bool ?? false,
                                   code: json["code"] as? String ?? "", version: json["version"] as? Int)
            }
        }
        return replies
    }

    private static func connected() -> Int32? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var limit = timeval(tv_sec: 5, tv_usec: 0)   // a hung OmniWM must not hold the key queue for good
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        let joined = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard joined == 0 else { close(fd); return nil }
        return fd
    }
}
