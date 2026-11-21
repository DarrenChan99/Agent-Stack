import Foundation
import Shared

// Fail open: any problem -> exit 0 with no stdout, so Claude Code falls back to its normal prompt.
// Every non-intentional failure is appended to ErrorLog so Perch can flash red instead of failing silently.
signal(SIGPIPE, SIG_IGN)

var input = (try? JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile())) as? [String: Any] ?? [:]
let env = ProcessInfo.processInfo.environment
if env["CLAUDE_MEM_INTERNAL"] != nil { exit(0) } // claude-mem's headless observer sessions aren't the user's agents
let event = input["hook_event_name"] as? String ?? ""
let blocking = Protocol.isBlocking(event: event, tool: input["tool_name"] as? String)
let wait = effectiveWaitSeconds(env: env)

func fail(_ why: String) -> Never {
    ErrorLog.append("hook", "\(event.isEmpty ? "?" : event): \(why)")
    exit(0)
}

input["ppid"] = Int(getppid())
input["__CFBundleIdentifier"] = env["__CFBundleIdentifier"]
input["TERM_PROGRAM"] = env["TERM_PROGRAM"]
input["job"] = env["CLAUDE_JOB_DIR"].map { URL(fileURLWithPath: $0).lastPathComponent } // bg job: claude attach <job>
input["perch_wait"] = wait // Perch must release a held prompt before we give up on it
for fd: Int32 in [0, 1, 2] { if let t = ttyname(fd) { input["tty"] = String(cString: t); break } }
if !blocking { input["tool_input"] = nil; input["tool_response"] = nil } // unused by Perch; can be MBs (Read/Write output)

let fd = socket(AF_UNIX, SOCK_STREAM, 0)
guard fd >= 0, let addr = Protocol.address(Protocol.socketPath) else { fail("socket() failed") }
var sndTimeout = timeval(tv_sec: 2, tv_usec: 0) // a server that accepts but never reads must not wedge us
setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size))
guard Protocol.withSockaddr(addr, { connect(fd, $0, $1) }) == 0 else {
    let e = errno
    // ENOENT/ECONNREFUSED: Perch isn't running (quit, or mid-relaunch). Logged; Perch only alarms on failures while it runs.
    fail("connect: \(String(cString: strerror(e)))")
}

let msg = Array((Protocol.line(input) + "\n").utf8)
let sent = write(fd, msg, msg.count) // blocking: short only when SO_SNDTIMEO fired (Perch not reading for 2s)
guard sent == msg.count else { fail("send stalled (Perch busy?) after \(max(sent, 0))/\(msg.count) bytes") }
guard blocking else { exit(0) }

// Wait for one reply line; self-timeout = hook timeout - 10s. EOF without a reply is Perch saying "use the normal prompt".
let deadline = Date().addingTimeInterval(Double(wait))
var reply = [UInt8]()
var buf = [UInt8](repeating: 0, count: 4096)
while !reply.contains(10) {
    let left = Int32(clamping: Int(deadline.timeIntervalSinceNow * 1000))
    var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    guard left > 0 else { fail("no reply from Perch in \(wait)s") }
    let r = poll(&p, 1, left)
    if r < 0 && errno == EINTR { continue }
    guard r > 0 else { fail("no reply from Perch in \(wait)s") }
    let n = read(fd, &buf, buf.count)
    guard n > 0 else { exit(0) } // EOF: Perch released the prompt (dismissed, DND, timed hold) — intentional
    reply += buf[0..<n]
}
FileHandle.standardOutput.write(Data(reply[0...reply.firstIndex(of: 10)!]))
exit(0)
