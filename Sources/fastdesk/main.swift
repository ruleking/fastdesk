import AppKit
import Foundation

let usage = """
    fastdesk: fixed-resolution, low-latency remote desktop between two Macs.

    On the Mac you want to control:
      fastdesk host [--size WxH] [--fps 60] [--mbps 150] [--display N] [--port 7878]
                    [--open] [--video-cursor] [--stats]

    On the Mac you sit at:
      fastdesk connect <ip> [--key KEY] [--fullscreen] [--no-grab] [--port 7878] [--stats]

    Without a command, fastdesk.app opens with a menu bar item and a connect window.

    The host prints a key on first run. Give it to the client once with --key; it is remembered.
    host --open needs no key: anyone on the network can then view and control that Mac.

    Client hotkeys (Ctrl+Option+Cmd +):  F fullscreen   G system shortcuts local/remote   Q quit
    """

func fail(_ s: String) -> Never {
    log(s)
    exit(2)
}

var args = Array(CommandLine.arguments.dropFirst())
// Opened as an app (no command, or only the flags macOS adds): show the UI.
if isApp, args.first.map({ $0.hasPrefix("-") }) ?? true { AppUI.run() }
guard let mode = args.first else { fail(usage) }
args.removeFirst()

func value(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag) else { return nil }
    guard i + 1 < args.count else { fail("\(flag) needs a value") }
    let v = args[i + 1]
    args.removeSubrange(i...i + 1)
    return v
}
func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}
func int(_ flag: String, _ range: ClosedRange<Int>) -> Int? {
    guard let s = value(flag) else { return nil }
    guard let n = Int(s), range.contains(n) else { fail("\(flag): expected a number in \(range)") }
    return n
}

switch mode {
case "host":
    var o = HostOptions()
    if let p = int("--port", 1...65535) { o.port = UInt16(p) }
    if let f = int("--fps", 1...120) { o.fps = f }
    if let m = int("--mbps", 1...500) { o.mbps = m }
    if let d = int("--display", 1...16) { o.display = d }
    if let s = value("--size"), s != "auto" {
        let parts = s.lowercased().split(separator: "x").compactMap { Int($0) }
        guard parts.count == 2, parts[0] >= 320, parts[1] >= 200, parts[0] <= 8192, parts[1] <= 8192
        else { fail("--size: expected WIDTHxHEIGHT, e.g. 3440x1440") }
        o.width = parts[0] & ~1
        o.height = parts[1] & ~1
    }
    o.advertise = !flag("--no-advertise")
    o.testPattern = flag("--test-pattern")
    o.stats = flag("--stats")
    o.videoCursor = flag("--video-cursor")
    o.lowLatency = !flag("--no-low-latency")
    o.linkTest = flag("--linktest")
    if let b = int("--burst-kb", 0...100_000) { o.burstKB = b }
    let open = flag("--open")
    if !args.isEmpty { fail("unknown argument: \(args[0])\n\n\(usage)") }

    let key: String
    if open {
        key = openKey
        log("host: OPEN mode, no key. Anyone on this network can view and control this Mac.")
    } else if let k = loadKey() {
        key = k
    } else {
        key = generateKey()
        saveKey(key)
    }
    if !open, ProcessInfo.processInfo.environment["FASTDESK_KEY"] == nil {
        log("host: key \(key)   (on the client, once: fastdesk connect <ip> --key \(key))")
    }
    let host = Host(options: o, key: key)
    do { try host.run() } catch { fail("host: \(error.localizedDescription)") }
    RunLoop.main.run()

case "connect":
    var o = ClientOptions()
    if let p = int("--port", 1...65535) { o.port = UInt16(p) }
    let given = value("--key")
    o.fullscreen = flag("--fullscreen")
    o.grab = !flag("--no-grab")
    o.stats = flag("--stats")
    guard args.count == 1, !args[0].hasPrefix("-") else { fail(usage) }
    o.host = args[0]

    if let given { saveKey(given) }
    var keys: [String] = []
    if let k = given ?? loadKey() { keys.append(k) }
    if !keys.contains(openKey) { keys.append(openKey) }  // for hosts started with --open
    let app = NSApplication.shared
    let client = Client(options: o, keys: keys)
    app.delegate = client
    app.setActivationPolicy(.regular)
    app.run()

case "linktest":
    var port: UInt16 = 7878
    if let p = int("--port", 1...65000) { port = UInt16(p) }
    let given = value("--key")
    guard args.count == 1, !args[0].hasPrefix("-") else { fail("usage: fastdesk linktest <ip> [--port 7878] [--key KEY]") }
    guard let key = given ?? loadKey() else { fail("linktest: no key. Pass --key <key printed by the host>.") }
    LinkTestClient(host: args[0], port: port, key: key).run()

default:
    fail(usage)
}
