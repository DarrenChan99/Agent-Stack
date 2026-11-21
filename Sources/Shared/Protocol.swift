import Foundation

/// Wire protocol between perch-hook and the app: newline-delimited JSON over a Unix socket.
public enum Protocol {
    public static var socketPath: String {
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        return home + "/Library/Application Support/Perch/perch.sock"
    }

    /// Blocking: PermissionRequest, Stop, and PreToolUse for AskUserQuestion only.
    /// Everything else (SessionStart/End, other tools, Subagent*, Notification, UserPromptSubmit) is fire-and-forget.
    public static func isBlocking(event: String, tool: String?) -> Bool {
        switch event {
        case "PermissionRequest", "Stop": return true
        case "PreToolUse": return tool == "AskUserQuestion"
        default: return false
        }
    }

    public static func permission(allow: Bool, message: String? = nil,
                                  updatedPermissions: [[String: Any]]? = nil) -> [String: Any] {
        var d: [String: Any] = ["behavior": allow ? "allow" : "deny"]
        if let message { d["message"] = message }
        if let updatedPermissions { d["updatedPermissions"] = updatedPermissions }
        return ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": d]]
    }

    public static func askAnswer(questions: Any, answers: [String: String]) -> [String: Any] {
        ["hookSpecificOutput": [
            "hookEventName": "PreToolUse", "permissionDecision": "allow",
            "updatedInput": ["questions": questions, "answers": answers],
        ]]
    }

    public static func stopBlock(reason: String) -> [String: Any] {
        ["decision": "block", "reason": reason]
    }

    /// One JSON object as a single line (no trailing newline).
    public static func line(_ obj: [String: Any]) -> String {
        let d = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: d, as: UTF8.self)
    }
}

public extension Protocol {
    /// sockaddr_un for `path`, nil if it doesn't fit.
    static func address(_ path: String) -> sockaddr_un? {
        var a = sockaddr_un()
        a.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: a.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: path.utf8) }
        return a
    }

    /// Run a bind/connect-style call against a sockaddr_un.
    static func withSockaddr<T>(_ a: sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var a = a
        return withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
}

/// Seconds the hook waits for a reply: PERCH_HOOK_TIMEOUT (default 600 if unset; installer writes 120 — Perch releases prompts at 90s, clamped 11...3600) minus 10.
public func effectiveWaitSeconds(env: [String: String]) -> Int {
    let n = Double(env["PERCH_HOOK_TIMEOUT"] ?? "").flatMap { $0.isFinite ? $0 : nil } ?? 600
    return Int(min(max(n, 11), 3600)) - 10
}

/// Append-only failure log shared by perch-hook and the app: "<unix ts>\t<source>\t<message>" per line.
/// The app turns recent "hook" lines into the red ring; "usage" lines are for diagnosis.
public enum ErrorLog {
    public static var path: String { (Protocol.socketPath as NSString).deletingLastPathComponent + "/errors.log" }

    public static func append(_ source: String, _ message: String, path: String = ErrorLog.path) {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var st = stat()
        if fstat(fd, &st) == 0, st.st_size > 256_000 { ftruncate(fd, 0) } // ponytail: drop history past 256KB
        let clean = message.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
        let line = Array("\(Int(Date().timeIntervalSince1970))\t\(source)\t\(clean)\n".utf8)
        _ = write(fd, line, line.count) // O_APPEND + one small write: lines from concurrent hooks don't interleave
    }

    /// Lines from `source` written at or after `since`, oldest first.
    public static func entries(_ source: String, since: Date, path: String = ErrorLog.path) -> [(Date, String)] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", maxSplits: 2).map(String.init)
            guard f.count == 3, f[1] == source, let t = Double(f[0]) else { return nil }
            return t >= since.timeIntervalSince1970.rounded(.down) ? (Date(timeIntervalSince1970: t), f[2]) : nil // 1s resolution
        }
    }
}
