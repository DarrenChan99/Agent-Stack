import Foundation
import Testing
import Shared
@testable import Perch

private func errors(_ home: String) -> String {
    (try? String(contentsOfFile: home + "/Library/Application Support/Perch/errors.log", encoding: .utf8)) ?? ""
}

@Test func hookLogsWhenPerchIsDown() throws {
    let home = "/tmp/pt\(UInt32.random(in: 0..<1_000_000))"; defer { try? FileManager.default.removeItem(atPath: home) }
    let (status, out, _) = try runHook(home: home, stdin: Data(#"{"hook_event_name":"Stop"}"#.utf8), limit: 5)
    #expect(status == 0 && out.isEmpty) // still fails open
    #expect(errors(home).contains("\thook\tStop: connect:"))
}

@Test func hookLogsWhenPerchNeverReplies() throws {
    let (home, s) = try silentServerHome(); defer { close(s); try? FileManager.default.removeItem(atPath: home) }
    let (status, out, secs) = try runHook(home: home, env: ["PERCH_HOOK_TIMEOUT": "11"],
                                          stdin: Data(#"{"hook_event_name":"PermissionRequest"}"#.utf8), limit: 5)
    #expect(status == 0 && out.isEmpty && secs < 3)
    #expect(errors(home).contains("PermissionRequest: no reply from Perch in 1s"))
}

@Test func hookSlimsFireAndForgetAndSendsDeadline() throws {
    let (home, s) = try silentServerHome(); defer { close(s); try? FileManager.default.removeItem(atPath: home) }
    let ev = #"{"hook_event_name":"PostToolUse","tool_name":"Read","tool_input":{"a":1},"tool_response":"huge"}"#
    let (status, _, _) = try runHook(home: home, env: ["PERCH_HOOK_TIMEOUT": "120"], stdin: Data(ev.utf8), limit: 5)
    #expect(status == 0)
    let c = accept(s, nil, nil); defer { close(c) }
    var buf = [UInt8](repeating: 0, count: 65536)
    let n = read(c, &buf, buf.count)
    let o = try #require(try JSONSerialization.jsonObject(with: Data(buf[0..<max(n, 0)])) as? [String: Any])
    #expect(o["tool_input"] == nil && o["tool_response"] == nil)
    #expect(o["tool_name"] as? String == "Read" && o["perch_wait"] as? Int == 110)
    #expect(errors(home).isEmpty) // a healthy delivery logs nothing
}

@MainActor @Test func healthAlarmsOnFailuresWhileRunningUntilDismissed() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("perch-health-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let suite = "perch-test-\(UUID())", d = UserDefaults(suiteName: suite)!
    defer { d.removePersistentDomain(forName: suite) }
    let settings = dir.appendingPathComponent("settings.json")
    try HookInstaller.install(settings: settings, hookPath: "/x/perch-hook")
    let h = Health(defaults: d); h.logPath = dir.appendingPathComponent("errors.log").path; h.settings = settings
    let now = Date().timeIntervalSince1970
    func log(_ t: Double, _ m: String) throws {
        let line = "\(Int(t))\thook\t\(m)\n"
        if let f = FileHandle(forWritingAtPath: h.logPath) { f.seekToEndOfFile(); f.write(Data(line.utf8)); f.closeFile() }
        else { try line.write(toFile: h.logPath, atomically: true, encoding: .utf8) }
    }

    try log(now - 100, "Stop: connect: Connection refused") // while Perch was down: no alarm
    try log(now + 2, "usage noise") // wrong source is ignored
    try String(contentsOfFile: h.logPath, encoding: .utf8).replacingOccurrences(of: "\thook\tusage", with: "\tusage\tusage")
        .write(toFile: h.logPath, atomically: true, encoding: .utf8)
    h.check(serverUp: true)
    #expect(h.problems.isEmpty)

    try log(now + 2, "PermissionRequest: no reply from Perch in 110s")
    h.check(serverUp: true)
    #expect(h.problems == ["Hook failed: PermissionRequest: no reply from Perch in 110s"])
    #expect(AgentDot.from(statuses: [.idle], pending: 0, alert: !h.problems.isEmpty) == .needsYou)

    h.acknowledge(serverUp: true, now: Date(timeIntervalSince1970: now + 3))
    #expect(h.problems.isEmpty)

    h.check(serverUp: false) // structural problems can't be dismissed away
    #expect(h.problems.count == 1)
    try HookInstaller.uninstall(settings: settings)
    h.check(serverUp: true)
    #expect(h.problems == ["Perch hooks are missing from ~/.claude/settings.json"])
}

@MainActor @Test func serverRebindsWhenSocketDeleted() throws {
    let path = "/tmp/pt\(UInt32.random(in: 0..<1_000_000)).sock"
    let server = SocketServer(path: path, store: SessionStore(), queue: PromptQueue())
    server.errorLog = path + ".log"; defer { unlink(path + ".log") }
    try server.start(); defer { server.stop() }
    #expect(server.isListening)
    unlink(path)
    #expect(!server.isListening)
    #expect(server.heal())
    #expect((try? String(contentsOfFile: path + ".log", encoding: .utf8))?.contains("rebound") == true)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0); defer { close(fd) }
    #expect(Protocol.withSockaddr(Protocol.address(path)!) { connect(fd, $0, $1) } == 0)
}
