import CryptoKit
import Foundation
import Network
import Security

// Wire format: [u32 length][u8 type][payload], big endian. Length counts type + payload.

enum Msg: UInt8 {
    // host -> client
    case config = 1  // u32 width, u32 height, u8 count, count x ([u32 len][parameter set])
    case frame = 2  // u8 flags (1 = keyframe), then HEVC NAL units, each 4-byte length prefixed
    case cursor = 3  // u64 id, then first time only: f32 hotX, hotY, width, height (points), PNG. Empty = pointer is in the video.
    // client -> host
    case mouse = 10  // u8 kind (0 move, 1 down, 2 up), u8 button, u8 clicks, f32 x, f32 y (0...1)
    case scroll = 11  // i32 dx, i32 dy, u8 precise
    case key = 12  // u16 keycode, u8 down, u64 flags
    case needKey = 13  // empty: ask for a keyframe
    // both ways
    case clipboard = 20  // UTF-8 text that was just copied on the sending Mac
    // link test only
    case probe = 30  // u32 size: please send that many bytes
    case probeData = 31
    case filler = 32
}

struct Writer {
    var data = Data()
    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    mutating func i32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
    mutating func f32(_ v: Float) { u32(v.bitPattern) }
}

struct Reader {
    private let d: Data
    private var i: Int
    init(_ d: Data) {
        self.d = d
        i = d.startIndex
    }
    var remaining: Int { d.endIndex - i }
    mutating func u8() -> UInt8 {
        guard remaining >= 1 else { return 0 }
        defer { i += 1 }
        return d[i]
    }
    mutating func u16() -> UInt16 {
        var v: UInt16 = 0
        for _ in 0..<2 { v = v << 8 | UInt16(u8()) }
        return v
    }
    mutating func u32() -> UInt32 {
        var v: UInt32 = 0
        for _ in 0..<4 { v = v << 8 | UInt32(u8()) }
        return v
    }
    mutating func u64() -> UInt64 {
        var v: UInt64 = 0
        for _ in 0..<8 { v = v << 8 | UInt64(u8()) }
        return v
    }
    mutating func i32() -> Int32 { Int32(bitPattern: u32()) }
    mutating func f32() -> Float { Float(bitPattern: u32()) }
    mutating func bytes(_ n: Int) -> Data {
        guard n >= 0, remaining >= n else {
            i = d.endIndex
            return Data()
        }
        defer { i += n }
        return d.subdata(in: i..<i + n)
    }
}

/// One framed, encrypted connection. Callbacks run on `queue`.
final class Channel {
    private let conn: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var inFlight = 0
    private var maxSendNanos: UInt64 = 0
    private var maxRecvNanos: UInt64 = 0
    private var closed = false

    var onMessage: ((Msg, Data) -> Void)?
    var onClose: ((String) -> Void)?

    init(_ conn: NWConnection, queue: DispatchQueue) {
        self.conn = conn
        self.queue = queue
    }

    /// Messages handed to the network that it has not taken yet. High means the link is behind.
    var pending: Int {
        lock.lock()
        defer { lock.unlock() }
        return inFlight
    }

    /// Longest time the network took to accept one message since the last call.
    func takeMaxSendNanos() -> UInt64 {
        lock.lock()
        defer {
            maxSendNanos = 0
            lock.unlock()
        }
        return maxSendNanos
    }

    /// Longest time one message body took to arrive, after its header, since the last call.
    func takeMaxRecvNanos() -> UInt64 {
        lock.lock()
        defer {
            maxRecvNanos = 0
            lock.unlock()
        }
        return maxRecvNanos
    }

    func start(onReady: @escaping () -> Void) {
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                onReady()
                self.readHeader()
            case .waiting(let e): self.close("\(e)")
            case .failed(let e): self.close("\(e)")
            case .cancelled: self.close("cancelled")
            default: break
            }
        }
        conn.start(queue: queue)
    }

    func send(_ type: Msg, _ payload: Data = Data()) {
        var out = Data(capacity: payload.count + 5)
        withUnsafeBytes(of: UInt32(payload.count + 1).bigEndian) { out.append(contentsOf: $0) }
        out.append(type.rawValue)
        out.append(payload)
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        inFlight += 1
        lock.unlock()
        let t0 = DispatchTime.now().uptimeNanoseconds
        conn.send(
            content: out,
            completion: .contentProcessed { [weak self] err in
                guard let self else { return }
                self.lock.lock()
                self.inFlight -= 1
                self.maxSendNanos = max(self.maxSendNanos, DispatchTime.now().uptimeNanoseconds - t0)
                self.lock.unlock()
                if let err { self.queue.async { self.close("\(err)") } }
            })
    }

    func close(_ reason: String = "closed") {
        lock.lock()
        let was = closed
        closed = true
        lock.unlock()
        if was { return }
        conn.stateUpdateHandler = nil
        conn.cancel()
        // Handlers are left in place: close can come from another queue than the one reading.
        onClose?(reason)
    }

    private func readHeader() {
        conn.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] d, _, _, err in
            guard let self else { return }
            guard let d, d.count == 5, err == nil else {
                self.close(err.map { "\($0)" } ?? "peer closed")
                return
            }
            var r = Reader(d)
            let len = Int(r.u32())
            let type = r.u8()
            guard len >= 1, len <= 64 << 20 else {
                self.close("bad frame length")
                return
            }
            if len == 1 {
                self.deliver(type, Data())
                self.readHeader()
            } else {
                self.readBody(type, len - 1)
            }
        }
    }

    private func readBody(_ type: UInt8, _ n: Int) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        conn.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self] d, _, _, err in
            guard let self else { return }
            self.lock.lock()
            self.maxRecvNanos = max(self.maxRecvNanos, DispatchTime.now().uptimeNanoseconds - t0)
            self.lock.unlock()
            guard let d, d.count == n, err == nil else {
                self.close(err.map { "\($0)" } ?? "peer closed")
                return
            }
            self.deliver(type, d)
            self.readHeader()
        }
    }

    private func deliver(_ type: UInt8, _ body: Data) {
        lock.lock()
        let dead = closed
        lock.unlock()
        guard !dead, let m = Msg(rawValue: type) else { return }
        onMessage?(m, body)
    }
}

/// TCP with TLS, authenticated and encrypted by a pre-shared key. No key, no connection.
func netParams(key: String) -> NWParameters {
    let tls = NWProtocolTLS.Options()
    let sk = SymmetricKey(data: Data(key.utf8))
    let code = Data(HMAC<SHA256>.authenticationCode(for: Data("fastdesk-v1".utf8), using: sk))
    let psk = code.withUnsafeBytes { DispatchData(bytes: $0) }
    let ident = Data("fastdesk".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
    sec_protocol_options_add_pre_shared_key(
        tls.securityProtocolOptions, psk as __DispatchData, ident as __DispatchData)
    sec_protocol_options_append_tls_ciphersuite(
        tls.securityProtocolOptions,
        tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    // Screen traffic is mostly tiny frames, so TCP keeps its sending window small. A sudden big
    // frame then goes out in several rounds, each waiting for the other side to acknowledge.
    // With delayed acknowledgements each round cost tens of ms (measured: up to 509 ms for one
    // 508 KB frame on a clean gigabit link). Acknowledge at once instead.
    tcp.disableAckStretching = true
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 5
    tcp.keepaliveInterval = 2
    tcp.keepaliveCount = 3
    let p = NWParameters(tls: tls, tcp: tcp)
    p.allowLocalEndpointReuse = true
    return p
}

/// Key used by `host --open`. Publicly known, so it gives no protection: anyone who can reach the
/// port can view and control the host.
let openKey = "fastdesk-open"

/// Bonjour service type a host announces itself under.
let bonjourType = "_fastdesk._tcp"

/// True when running as fastdesk.app rather than as a command in a terminal.
let isApp = Bundle.main.bundleURL.pathExtension == "app"

/// macOS grants Screen Recording and Accessibility to the app that started the process.
let permissionOwner = isApp ? "fastdesk" : "your terminal app"

// MARK: - Key file (~/.fastdesk/key)

private var keyURL: URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".fastdesk/key")
}

func loadKey() -> String? {
    if let env = ProcessInfo.processInfo.environment["FASTDESK_KEY"], !env.isEmpty { return env }
    guard let s = try? String(contentsOf: keyURL, encoding: .utf8) else { return nil }
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? nil : t
}

func saveKey(_ key: String) {
    // A key given through the environment is for one run only: never let it replace the saved one.
    if ProcessInfo.processInfo.environment["FASTDESK_KEY"] != nil { return }
    let dir = keyURL.deletingLastPathComponent()
    try? FileManager.default.createDirectory(
        at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    FileManager.default.createFile(
        atPath: keyURL.path, contents: Data((key + "\n").utf8), attributes: [.posixPermissions: 0o600])
}

func generateKey() -> String {
    let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
    var rng = SystemRandomNumberGenerator()
    return String((0..<24).map { _ in alphabet.randomElement(using: &rng)! })
}

func log(_ s: String) {
    FileHandle.standardError.write(Data((s + "\n").utf8))
}
