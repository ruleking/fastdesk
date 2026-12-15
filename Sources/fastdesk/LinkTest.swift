import Foundation
import Network

// Measures how long a sudden large message takes to cross the link, the way a full-screen change
// does in the middle of a stream of tiny frames, over three transports: TLS over TCP (what the
// stream uses), plain TCP, and UDP. Started with `host --linktest`; run with `fastdesk linktest <ip>`.
//
// Ports, relative to the host port: +1 TLS, +2 plain TCP, +3 UDP.

private func plainTCP() -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.disableAckStretching = true
    let p = NWParameters(tls: nil, tcp: tcp)
    p.allowLocalEndpointReuse = true
    return p
}

private let udpPayload = 1200

final class LinkTestServer {
    private let q = DispatchQueue(label: "fastdesk.linktest")
    private var listeners: [NWListener] = []
    private var channels: [ObjectIdentifier: (Channel, DispatchSourceTimer)] = [:]
    private var udp: [NWConnection] = []

    init(port: UInt16, key: String) throws {
        for (offset, params) in [(1, netParams(key: key)), (2, plainTCP())] {
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port + UInt16(offset))!)
            l.newConnectionHandler = { [weak self] conn in self?.acceptTCP(conn) }
            l.start(queue: q)
            listeners.append(l)
        }
        let u = try NWListener(using: .udp, on: NWEndpoint.Port(rawValue: port + 3)!)
        u.newConnectionHandler = { [weak self] conn in self?.acceptUDP(conn) }
        u.start(queue: q)
        listeners.append(u)
        log("host: link test on ports \(port + 1) (TLS), \(port + 2) (TCP), \(port + 3) (UDP)")
    }

    func stop() {
        listeners.forEach { $0.cancel() }
        q.async {
            self.channels.values.forEach { $0.1.cancel(); $0.0.close() }
            self.channels.removeAll()
            self.udp.forEach { $0.cancel() }
        }
    }

    private func acceptTCP(_ conn: NWConnection) {
        let ch = Channel(conn, queue: q)
        // Tiny messages at 60 Hz, like a calm screen, so TCP is in the same state as in real use.
        let filler = DispatchSource.makeTimerSource(queue: q)
        filler.schedule(deadline: .now() + 0.1, repeating: 1.0 / 60)
        filler.setEventHandler { ch.send(.filler, Data(count: 1000)) }
        ch.onMessage = { m, d in
            guard m == .probe else { return }
            var r = Reader(d)
            let size = min(Int(r.u32()), 8 << 20)
            ch.send(.probeData, Data(count: size))
        }
        ch.onClose = { [weak self, weak ch] _ in
            guard let self, let ch else { return }
            self.channels.removeValue(forKey: ObjectIdentifier(ch))?.1.cancel()
        }
        channels[ObjectIdentifier(ch)] = (ch, filler)
        ch.start { filler.resume() }
    }

    private func acceptUDP(_ conn: NWConnection) {
        udp.append(conn)
        if udp.count > 8 { udp.removeFirst().cancel() }
        conn.start(queue: q)
        func next() {
            conn.receiveMessage { d, _, _, err in
                guard err == nil, let d, d.count >= 4 else { return }
                var r = Reader(d)
                let size = min(Int(r.u32()), 8 << 20)
                let total = (size + udpPayload - 1) / udpPayload
                conn.batch {
                    for i in 0..<total {
                        var w = Writer()
                        w.u32(UInt32(i))
                        w.u32(UInt32(total))
                        w.data.append(Data(count: udpPayload - 8))
                        conn.send(content: w.data, completion: .idempotent)
                    }
                }
                next()
            }
        }
        next()
    }
}

final class LinkTestClient {
    private let host: String
    private let port: UInt16
    private let key: String
    private let q = DispatchQueue(label: "fastdesk.linktest")
    private let sizes = [100, 500, 1500]  // KB
    private let reps = 4

    init(host: String, port: UInt16, key: String) {
        self.host = host
        self.port = port
        self.key = key
    }

    func run() {
        print("Time for one sudden message to arrive, in ms (\(reps) tries each). Gigabit ideal: 100 KB ~1, 500 KB ~5, 1500 KB ~13.\n")
        runTCP("TLS over TCP", port + 1, netParams(key: key)) {
            self.runTCP("plain TCP  ", self.port + 2, plainTCP()) {
                self.runUDP {
                    print("\nPaste this whole block back.")
                    exit(0)
                }
            }
        }
        dispatchMain()
    }

    private func line(_ name: String, _ kb: Int, _ ms: [Double], _ extra: String = "") {
        let list = ms.map { String(format: "%6.1f", $0) }.joined(separator: " ")
        print("\(name)  \(String(format: "%5d", kb)) KB: \(list)\(extra)")
    }

    private func runTCP(_ name: String, _ port: UInt16, _ params: NWParameters, done: @escaping () -> Void) {
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params)
        let ch = Channel(conn, queue: q)
        var plan = sizes.flatMap { s in Array(repeating: s, count: reps) }
        var results: [Int: [Double]] = [:]
        var current = 0
        var t0: UInt64 = 0
        var finished = false
        func finish(_ note: String?) {
            if finished { return }
            finished = true
            if let note { print("\(name): \(note)") }
            for s in sizes where results[s] != nil { line(name, s, results[s]!) }
            ch.close()
            done()
        }
        func probe() {
            guard !plan.isEmpty else { return finish(nil) }
            current = plan.removeFirst()
            // A quiet second first, with only the tiny messages flowing.
            q.asyncAfter(deadline: .now() + 1) {
                var w = Writer()
                w.u32(UInt32(current * 1000))
                t0 = DispatchTime.now().uptimeNanoseconds
                ch.send(.probe, w.data)
            }
        }
        ch.onMessage = { m, _ in
            guard m == .probeData else { return }
            results[current, default: []].append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
            probe()
        }
        ch.onClose = { reason in finish("connection ended (\(reason)). Is the host running with --linktest?") }
        ch.start { probe() }
    }

    private func runUDP(done: @escaping () -> Void) {
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port + 3)!, using: .udp)
        var plan = sizes.flatMap { s in Array(repeating: s, count: reps) }
        var results: [Int: [Double]] = [:]
        var lost: [Int: Int] = [:]
        var current = 0, expected = 0, got = 0
        var t0: UInt64 = 0, last: UInt64 = 0
        var round = 0
        func finish() {
            for s in sizes where results[s] != nil {
                line("UDP        ", s, results[s]!, "   packets lost: \(lost[s] ?? 0)")
            }
            conn.cancel()
            done()
        }
        func closeRound(_ id: Int) {
            guard id == round else { return }
            round += 1
            results[current, default: []].append(Double(last - t0) / 1e6)
            lost[current, default: 0] += max(0, expected - got)
            probe()
        }
        func probe() {
            guard !plan.isEmpty else { return finish() }
            current = plan.removeFirst()
            q.asyncAfter(deadline: .now() + 1) {
                expected = (current * 1000 + udpPayload - 1) / udpPayload
                got = 0
                var w = Writer()
                w.u32(UInt32(current * 1000))
                t0 = DispatchTime.now().uptimeNanoseconds
                last = t0
                conn.send(content: w.data, completion: .idempotent)
                let id = round
                // Lost packets never arrive: give up on the round after half a second.
                self.q.asyncAfter(deadline: .now() + 0.5) { closeRound(id) }
            }
        }
        func receive() {
            conn.receiveMessage { d, _, _, err in
                guard err == nil else { return }
                if let d, d.count >= 8 {
                    got += 1
                    last = DispatchTime.now().uptimeNanoseconds
                    if got == expected { closeRound(round) }
                }
                receive()
            }
        }
        conn.stateUpdateHandler = { state in
            if case .ready = state {
                receive()
                probe()
            } else if case .failed = state {
                print("UDP: failed")
                done()
            }
        }
        conn.start(queue: q)
    }
}
