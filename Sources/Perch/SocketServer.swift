import Foundation
import Observation
import Shared

/// One accepted hook connection. All callbacks run on the main queue; fds are non-blocking, so main never waits on I/O.
final class Connection {
    private let fd: Int32
    private var source: DispatchSourceRead?
    private var buf = Data()
    private var closed = false
    var onLine: (([String: Any], Connection) -> Void)?
    var onClose: (() -> Void)?

    init(fd: Int32) {
        self.fd = fd
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        s.setEventHandler { self.readable() } // strong: the source keeps the connection alive until close() cancels it
        source = s
    }
    func start() { source?.resume() }

    private func readable() {
        var chunk = [UInt8](repeating: 0, count: 65536)
        let n = read(fd, &chunk, chunk.count)
        if n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR) { return close() } // EOF/HUP: hook died or timed out
        if n > 0, onLine != nil {
            buf += chunk[0..<n]
            if let nl = buf.firstIndex(of: 10) {
                let obj = try? JSONSerialization.jsonObject(with: buf[buf.startIndex..<nl]) as? [String: Any]
                let cb = onLine; onLine = nil
                guard let obj else { ErrorLog.append("hook", "Perch got an unreadable event (\(nl) bytes)"); return close() }
                cb?(obj, self)
            } else if buf.count > 16_000_000 { ErrorLog.append("hook", "event over 16MB dropped"); close() }
        }
    }

    /// Write one line in full and close. On a full send buffer, wait up to 2s for the reader to drain.
    /// ponytail: blocks main during that wait; move to a write DispatchSource if replies get big or readers slow.
    func reply(_ line: String?) {
        if let line, !closed {
            let out = Array((line + "\n").utf8)
            var off = 0
            while off < out.count {
                let n = out[off...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                if n > 0 { off += n; continue }
                if n < 0 && errno == EINTR { continue }
                var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                if n < 0 && errno == EAGAIN && poll(&p, 1, 2000) > 0 { continue }
                break
            }
        }
        close()
    }

    func close() {
        guard !closed else { return }
        closed = true
        let cb = onClose; onClose = nil
        source?.cancel(); source = nil
        Darwin.close(fd)
        cb?()
    }
}

@MainActor
final class SocketServer {
    let path: String
    let store: SessionStore
    let queue: PromptQueue
    private var listener: DispatchSourceRead?
    private var inode: ino_t = 0
    var errorLog = ErrorLog.path
    var stopHold: Double = 120
    /// How long a permission/question waits on Perch before Claude gets it back. The card stays red after release
    /// (status .waiting), so the prompt "sits" in Perch while Claude's own terminal prompt takes over.
    var promptHold: Double = 90
    var dnd: () -> Bool = { false }

    init(path: String = Protocol.socketPath, store: SessionStore, queue: PromptQueue) {
        self.path = path; self.store = store; self.queue = queue
    }

    func start() throws {
        listener?.cancel(); listener = nil
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        unlink(path)
        let ls = socket(AF_UNIX, SOCK_STREAM, 0)
        guard ls >= 0, let addr = Protocol.address(path), Protocol.withSockaddr(addr, { bind(ls, $0, $1) }) == 0,
              listen(ls, SOMAXCONN) == 0 else { if ls >= 0 { Darwin.close(ls) }; throw POSIXError(.EADDRINUSE) }
        var st = stat(); stat(path, &st); inode = st.st_ino
        _ = fcntl(ls, F_SETFL, fcntl(ls, F_GETFL) | O_NONBLOCK)
        let s = DispatchSource.makeReadSource(fileDescriptor: ls, queue: .main)
        s.setEventHandler { [weak self] in
            while true {
                let c = accept(ls, nil, nil)
                if c < 0 { break }
                let conn = Connection(fd: c)
                conn.onLine = { e, conn in MainActor.assumeIsolated { self?.route(e, conn) } }
                conn.start()
            }
        }
        s.setCancelHandler { Darwin.close(ls) }
        s.resume()
        listener = s
    }

    func stop() { listener?.cancel(); listener = nil; unlink(path) }

    /// True while our socket file is still the one hooks will connect to. Another Perch (or a test) binding the same
    /// path, or anything deleting it, silently orphans us: every hook would then fail to connect.
    var isListening: Bool {
        var st = stat()
        return listener != nil && stat(path, &st) == 0 && st.st_ino == inode
    }

    /// Rebind if the socket was lost. Returns false if it's still down.
    @discardableResult func heal() -> Bool {
        if isListening { return true }
        do { try start(); ErrorLog.append("hook", "Perch's socket was gone; rebound it", path: errorLog) } catch { return false }
        return isListening
    }

    func route(_ e: [String: Any], _ c: Connection) {
        let ev = e["hook_event_name"] as? String ?? ""
        let tool = e["tool_name"] as? String
        store.apply(e)
        guard let sid = e["session_id"] as? String, Protocol.isBlocking(event: ev, tool: tool) else { return c.close() }
        if ev != "Stop" && dnd() { return c.close() } // DND: never hold Claude for a prompt nobody will see
        let kind: PromptItem.Kind
        if ev == "Stop" {
            guard store.sessions[sid]?.holdNextStop == true else { return c.close() } // default: don't hold Stop
            store.sessions[sid]?.holdNextStop = false // one use
            kind = .stop
        } else {
            guard let k = Self.promptKind(e) else { return c.close() }
            kind = k
        }
        let id = queue.enqueue(sessionId: sid, kind: kind, reply: { c.reply($0) })
        c.onClose = { [queue] in MainActor.assumeIsolated { queue.remove(id) } }
        // Release before the hook's own deadline (perch_wait), so a held prompt never reads as a delivery failure.
        let hold = min(ev == "Stop" ? stopHold : promptHold, max(Double(e["perch_wait"] as? Int ?? 110) - 5, 1))
        DispatchQueue.main.asyncAfter(deadline: .now() + hold) { c.reply(nil) }
    }
}

extension SocketServer {
    /// What a blocking PermissionRequest / AskUserQuestion shows; nil = nothing to ask (let it through).
    nonisolated static func promptKind(_ e: [String: Any]) -> PromptItem.Kind? {
        let input = e["tool_input"] as? [String: Any] ?? [:]
        if e["hook_event_name"] as? String == "PermissionRequest" {
            let tool = e["tool_name"] as? String ?? "?"
            if tool == "ExitPlanMode" { return .plan(text: input["plan"] as? String ?? "") }
            return .permission(tool: tool, input: input, suggestions: e["permission_suggestions"] as? [[String: Any]])
        }
        let raw = input["questions"] ?? []
        let qs = (raw as? [[String: Any]] ?? []).map {
            Question(text: $0["question"] as? String ?? "",
                     options: ($0["options"] as? [[String: Any]] ?? []).compactMap { o in
                         (o["label"] as? String).map { ($0, o["description"] as? String) } },
                     multiSelect: $0["multiSelect"] as? Bool ?? false)
        }
        return qs.isEmpty ? nil : .question(questions: qs, raw: raw)
    }
}

/// Communication health for the red ring: hook failures since launch (or the last dismiss), a dead socket,
/// or hooks missing from settings.json. Checked every 30s and on panel open.
@MainActor @Observable
final class Health {
    private(set) var problems: [String] = []
    @ObservationIgnored let launched = Date()
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored var logPath = ErrorLog.path
    @ObservationIgnored var settings = SettingsLogic.settingsURL

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private var acked: Date {
        get { Date(timeIntervalSince1970: defaults.double(forKey: "healthAckedAt")) }
        set { defaults.set(newValue.timeIntervalSince1970, forKey: "healthAckedAt") }
    }

    func check(serverUp: Bool) {
        var p: [String] = []
        if !serverUp { p.append("Perch can't listen for hooks — agents are invisible to it") }
        if !SettingsLogic.hooksInstalled(settings: settings) { p.append("Perch hooks are missing from ~/.claude/settings.json") }
        // Failures before launch happened while Perch was down (quit / relaunching): nothing to alarm about now.
        let fails = ErrorLog.entries("hook", since: max(launched.addingTimeInterval(1), acked), path: logPath)
        if let last = fails.last {
            p.append(fails.count == 1 ? "Hook failed: \(last.1)" : "\(fails.count) hook failures — last: \(last.1)")
        }
        if p != problems { problems = p }
    }

    /// Dismiss the current hook failures; structural problems (dead socket, missing hooks) come back on the next check.
    func acknowledge(serverUp: Bool, now: Date = Date()) {
        acked = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.up))
        check(serverUp: serverUp)
    }
}
