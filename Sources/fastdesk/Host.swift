import AppKit
import ApplicationServices
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Network
@preconcurrency import ScreenCaptureKit
import VideoToolbox

struct HostOptions {
    var port: UInt16 = 7878
    var width = 0  // 0 x 0 = the display's own pixel size
    var height = 0
    var fps = 60
    var mbps = 150
    var display = 0  // 0 = main display, otherwise 1-based index from the list printed at start
    var displayID: CGDirectDisplayID = 0  // set by the app instead of `display`
    var advertise = true  // announce on the local network, so clients can find this Mac by name
    var testPattern = false  // moving bar instead of the screen; input is ignored
    var stats = false
    var videoCursor = false  // draw the pointer into the video instead of sending its shape
    var lowLatency = true  // encoder low-latency rate control; off adds about 60 ms of delay
    var linkTest = false  // also answer `fastdesk linktest` on the three ports above this one
    var burstKB = 200  // a frame larger than this is replaced by a coarse one and sharpened after; 0 = off
}

/// Counters for one reporting interval. Every place a frame can be lost has its own name.
private final class HostStats {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var maxes: [String: Double] = [:]
    private var bytes = 0
    private var encodeNanos: UInt64 = 0

    func count(_ key: String) {
        lock.lock()
        counts[key, default: 0] += 1
        lock.unlock()
    }
    func peak(_ key: String, _ v: Double) {
        lock.lock()
        maxes[key] = max(maxes[key] ?? 0, v)
        lock.unlock()
    }
    func encoded(bytes n: Int, nanos: UInt64) {
        lock.lock()
        counts["sent", default: 0] += 1
        bytes += n
        encodeNanos += nanos
        maxes["encodeMs"] = max(maxes["encodeMs"] ?? 0, Double(nanos) / 1e6)
        maxes["frameKB"] = max(maxes["frameKB"] ?? 0, Double(n) / 1024)
        lock.unlock()
    }
    func report(seconds: Double) -> String {
        lock.lock()
        defer {
            counts.removeAll(keepingCapacity: true)
            maxes.removeAll(keepingCapacity: true)
            bytes = 0
            encodeNanos = 0
            lock.unlock()
        }
        func c(_ k: String) -> Int { counts[k] ?? 0 }
        func m(_ k: String) -> Double { maxes[k] ?? 0 }
        let sent = c("sent")
        let avg = sent > 0 ? Double(encodeNanos) / Double(sent) / 1e6 : 0
        return String(
            format:
                "sent %d (%.1f Mbit/s, biggest %.0f KB, capped %d) | captured %d, incomplete %d, late %d, link-dropped %d, encoder-skipped %d | encode avg %.1f max %.1f ms | send wait max %.0f ms, queue max %.0f | input max %.1f ms, backlog %.0f",
            sent, Double(bytes) * 8 / seconds / 1e6, m("frameKB"), c("capped"),
            c("captured"), c("incomplete"), c("late"), c("linkDropped"), c("encoderSkipped"),
            avg, m("encodeMs"), m("sendWaitMs"), m("queue"), m("inputMs"), m("backlog"))
    }
}

enum HostEvent {
    case client(String?)  // address of the client that connected, nil when it left
    case capturing
    case captureFailed(String)
    case listenFailed(String)
}

final class Once {
    private let lock = NSLock()
    private var done = false
    /// True the first time only.
    func testAndSet() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

final class Host: NSObject, SCStreamOutput, SCStreamDelegate {
    static let complained = Once()
    private var opt: HostOptions
    private let key: String
    /// Told about what happens, on any queue. Without one, a listener failure ends the process.
    var onEvent: ((HostEvent) -> Void)?
    private var stopped = false  // guarded by lock
    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
    private var targetDisplay: CGDirectDisplayID = 0
    // Two queues, so a busy encoder never delays input or the bookkeeping of what has been sent.
    private let q = DispatchQueue(label: "fastdesk.video")  // capture, encode, refine
    private let net = DispatchQueue(label: "fastdesk.net")  // connection state, input, pointer shapes
    // The connection itself runs here and does nothing slow, so "has this been sent yet" stays
    // accurate even while input injection is busy.
    private let io = DispatchQueue(label: "fastdesk.io")
    private var inbox: [(Msg, Data)] = []  // guarded by lock
    private var draining = false  // guarded by lock
    private let lock = NSLock()
    private let stats = HostStats()

    private var listener: NWListener?
    private var _channel: Channel?
    /// Read from both queues, written on `net`.
    private var channel: Channel? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _channel
        }
        set {
            lock.lock()
            _channel = newValue
            lock.unlock()
        }
    }
    private var session: VTCompressionSession?
    private var stream: SCStream?
    private var lastBuffer: CVPixelBuffer?
    private var lastFrameAt = DispatchTime.now()
    private var refineLeft = 0
    private var lastSubmitNanos: UInt64 = 0
    private var forceKey = true
    // Burst cap. An oversized frame is thrown away and the same picture sent again as a coarse
    // keyframe; the quality floor is then lifted in steps so the picture sharpens.
    private var burstPending = false  // guarded by lock: an oversized frame was thrown away
    private var burstAt: UInt64 = 0  // on q: when the coarse replacement was encoded
    private var qpFloor = 0  // on q: what the encoder is set to now; 0 = no floor
    private var displayBounds = CGRect.zero
    private var buttonsDown = Set<UInt8>()
    private var keysDown = Set<UInt16>()
    private var timers: [DispatchSourceTimer] = []
    private var patternFrame = 0
    private var noise: [UInt8] = []
    private var fakeDesktops: [[UInt8]] = []
    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private var awake: NSObjectProtocol?
    private var statsFile: FileHandle?
    private var linkTest: LinkTestServer?
    static func clock() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }
    private var sentCursors = Set<UInt64>()  // on net
    private var polledCursor: UInt64 = 0  // on main
    private var cursorTimer: Timer?
    private var clipTimer: Timer?
    private var clipCount = NSPasteboard.general.changeCount  // main
    private var clipText = ""  // main: last text sent or received, so it is not echoed back

    init(options: HostOptions, key: String) {
        opt = options
        self.key = key
    }

    func run() throws {
        if !opt.testPattern { checkPermissions() }
        pickDisplay()
        try makeEncoder()
        try startListener()
        if opt.linkTest { linkTest = try LinkTestServer(port: opt.port, key: key) }
        awake = ProcessInfo.processInfo.beginActivity(
            options: [.idleDisplaySleepDisabled, .userInitiated], reason: "fastdesk host")

        if opt.testPattern {
            every(1.0 / Double(opt.fps)) { [weak self] in self?.patternTick() }
        } else {
            startCapture()
        }
        // A still screen produces no new frames. Re-send the last one a couple of times so
        // the picture sharpens, and so a client that just connected gets a picture at all.
        every(0.1) { [weak self] in self?.refineTick() }
        if !opt.videoCursor {
            // The client draws its own pointer, so it moves with no delay. We only send its shape.
            cursorTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                self?.cursorTick()
            }
        }
        if !opt.testPattern {
            clipTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
                self?.clipTick()
            }
        }
        if opt.stats {
            // Also kept in a file, so a laggy moment can be looked up afterwards.
            let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".fastdesk/host.log").path
            if !opt.testPattern {
                FileManager.default.createFile(atPath: path, contents: nil)
                statsFile = FileHandle(forWritingAtPath: path)
            }
            every(2) { [weak self] in
                guard let self else { return }
                let line = "host: " + self.stats.report(seconds: 2)
                log(line)
                if let f = self.statsFile {
                    // Runs for weeks inside the app: start over at 5 MB.
                    if (try? f.offset()) ?? 0 > 5 << 20 { try? f.truncate(atOffset: 0) }
                    f.write(Data((Host.clock() + " " + line + "\n").utf8))
                }
            }
        }
        log("host: \(opt.width)x\(opt.height) @ \(opt.fps) fps, \(opt.mbps) Mbit/s, port \(opt.port)")
    }

    private func every(_ seconds: Double, _ body: @escaping () -> Void) {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + seconds, repeating: seconds, leeway: .milliseconds(1))
        t.setEventHandler(handler: body)
        t.resume()
        timers.append(t)
    }

    /// Stops sharing and frees the port. The object is not reusable afterwards.
    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        cursorTimer?.invalidate()
        clipTimer?.invalidate()
        timers.forEach { $0.cancel() }
        timers.removeAll()
        listener?.cancel()
        listener = nil
        linkTest?.stop()
        linkTest = nil
        net.async {
            self.channel?.close("host stopped")
            self.channel = nil
            self.releaseInput()
        }
        q.async {
            if let st = self.stream { Task { try? await st.stopCapture() } }
            self.stream = nil
            if let s = self.session { VTCompressionSessionInvalidate(s) }
            self.session = nil
            self.lastBuffer = nil
        }
        if let awake { ProcessInfo.processInfo.endActivity(awake) }
        awake = nil
    }

    /// Chooses the display and, when no size was given, takes the display's own pixel size.
    private func pickDisplay() {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &n)
        ids = Array(ids.prefix(Int(n)))
        func pixels(_ id: CGDirectDisplayID) -> (Int, Int) {
            guard let m = CGDisplayCopyDisplayMode(id) else { return (CGDisplayPixelsWide(id), CGDisplayPixelsHigh(id)) }
            // Above 4K wide, send the point size instead: 5K at 60 fps is more than the link needs.
            return m.pixelWidth > 4096 ? (m.width, m.height) : (m.pixelWidth, m.pixelHeight)
        }
        if !opt.testPattern {
            for (i, id) in ids.enumerated() {
                let (w, h) = pixels(id)
                log("host: display \(i + 1): \(w)x\(h)\(id == CGMainDisplayID() ? " (main)" : "")")
            }
        }
        if opt.displayID != 0, ids.contains(opt.displayID) {
            targetDisplay = opt.displayID
        } else if opt.display >= 1, opt.display <= ids.count {
            targetDisplay = ids[opt.display - 1]
        } else {
            targetDisplay = CGMainDisplayID()
        }
        if opt.width == 0 || opt.height == 0 {
            let (w, h) = opt.testPattern ? (3440, 1440) : pixels(targetDisplay)
            opt.width = max(320, w) & ~1
            opt.height = max(200, h) & ~1
        }
    }

    private func checkPermissions() {
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            log("host: Screen Recording not granted. Allow it for \(permissionOwner) in")
            log("      System Settings > Privacy & Security > Screen & System Audio Recording, then restart.")
        }
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(prompt) {
            log("host: Accessibility not granted, so mouse and keyboard will not work. Allow it for")
            log("      \(permissionOwner) in System Settings > Privacy & Security > Accessibility, then restart.")
        }
    }

    /// Runs on the main thread.
    private func cursorTick() {
        guard let c = NSCursor.currentSystem else { return }
        let size = c.image.size
        guard size.width >= 1, size.height >= 1 else { return }
        // The image carries several resolutions (583 KB as TIFF). Take the one nearest 2x only.
        let want = Int(size.width * 2)
        let reps = c.image.representations.filter { $0.pixelsWide > 0 }
        guard let rep = reps.min(by: { abs($0.pixelsWide - want) < abs($1.pixelsWide - want) }),
            let cg = rep.cgImage(forProposedRect: nil, context: nil, hints: nil),
            let pixels = cg.dataProvider?.data as Data?
        else { return }
        var id: UInt64 = 0xcbf2_9ce4_8422_2325  // FNV-1a over the pixels and hot spot
        for b in pixels { id = (id ^ UInt64(b)) &* 0x100_0000_01b3 }
        id = (id ^ UInt64(cg.width)) &* 0x100_0000_01b3
        id = (id ^ UInt64(c.hotSpot.x.bitPattern)) &* 0x100_0000_01b3
        id = (id ^ UInt64(c.hotSpot.y.bitPattern)) &* 0x100_0000_01b3
        if id == polledCursor { return }
        polledCursor = id
        let hot = c.hotSpot
        net.async {
            guard let ch = self.channel else { return }
            var w = Writer()
            w.u64(id)
            // Each shape goes over once per connection; after that only its 8-byte id.
            if !self.sentCursors.contains(id) {
                guard let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
                else { return }
                self.sentCursors.insert(id)
                w.f32(Float(hot.x))
                w.f32(Float(hot.y))
                w.f32(Float(size.width))
                w.f32(Float(size.height))
                w.data.append(png)
            }
            ch.send(.cursor, w.data)
        }
    }

    /// Runs on the main thread. Copy here, paste on the client.
    private func clipTick() {
        let pb = NSPasteboard.general
        guard pb.changeCount != clipCount else { return }
        clipCount = pb.changeCount
        guard channel != nil, let s = pb.string(forType: .string), !s.isEmpty, s != clipText,
            s.utf8.count <= 1_000_000
        else { return }
        clipText = s
        channel?.send(.clipboard, Data(s.utf8))
    }

    private func setClipboard(_ d: Data) {
        guard let s = String(data: d, encoding: .utf8), !s.isEmpty else { return }
        DispatchQueue.main.async {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(s, forType: .string)
            self.clipText = s
            self.clipCount = pb.changeCount
        }
    }

    // MARK: - Encoder

    private func makeEncoder() throws {
        // Measured on an M1 Max at 3440x1440, 60 fps, with a full-screen change every 2 s:
        //   low-latency rate control,  40 Mbit/s: 35-60 of 120 frames skipped (shows as a freeze)
        //   low-latency rate control, 150 Mbit/s: none skipped, 17 ms encode delay
        //   default rate control,      40 Mbit/s: none skipped, but a constant 60 ms encode delay
        // So: low-latency mode with a budget large enough that it never has to skip. The budget is
        // a ceiling for bursts; a normal desktop uses 1-5 Mbit/s.
        var s: VTCompressionSession?
        var st: OSStatus = -1
        for lowLatency in (opt.lowLatency ? [true, false] : [false]) {
            var specDict: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
            ]
            if lowLatency { specDict[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
            st = VTCompressionSessionCreate(
            allocator: nil, width: Int32(opt.width), height: Int32(opt.height),
            codecType: kCMVideoCodecType_HEVC, encoderSpecification: specDict as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
            if st == noErr, s != nil {
                if opt.lowLatency, !lowLatency { log("host: low-latency encoder mode unavailable") }
                break
            }
        }
        guard st == noErr, let s else {
            throw NSError(
                domain: "fastdesk", code: Int(st),
                userInfo: [NSLocalizedDescriptionKey: "no hardware HEVC encoder (status \(st))"])
        }
        func set(_ k: CFString, _ v: CFTypeRef) { VTSessionSetProperty(s, key: k, value: v) }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_MaxFrameDelayCount, 0 as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 36000 as CFNumber)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, opt.fps as CFNumber)
        set(kVTCompressionPropertyKey_AverageBitRate, (opt.mbps * 1_000_000) as CFNumber)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
    }

    /// Runs on `q`.
    private func encode(_ pb: CVPixelBuffer) {
        guard let ch = channel, let s = session else { return }
        // Link behind: skip before encoding, so the frames that do go out still decode in order.
        let waiting = ch.pending
        stats.peak("queue", Double(waiting))
        stats.peak("sendWaitMs", Double(ch.takeMaxSendNanos()) / 1e6)
        if waiting > 3 {
            stats.count("linkDropped")
            return
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        let replacing = burstPending
        burstPending = false
        lock.unlock()
        if replacing {
            burstAt = t0
            forceKey = true
        }
        // Coarse for the replacement, in between for the next quarter second, then no floor.
        let since = burstAt == 0 ? UInt64.max : t0 - burstAt
        let floor = since < 100_000_000 ? 42 : since < 250_000_000 ? 34 : 0
        if floor != qpFloor {
            qpFloor = floor
            VTSessionSetProperty(
                s, key: kVTCompressionPropertyKey_MinAllowedFrameQP, value: (floor == 0 ? 1 : floor) as CFNumber)
        }
        // Only a frame encoded without a floor can be replaced, so this cannot loop.
        let cap = floor == 0 && since > 500_000_000 ? opt.burstKB * 1024 : 0
        var props: CFDictionary?
        if forceKey {
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            forceKey = false
        }
        lastSubmitNanos = t0
        let pts = CMTime(value: Int64(t0 / 1000), timescale: 1_000_000)
        let stats = self.stats
        VTCompressionSessionEncodeFrame(
            s, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: props, infoFlagsOut: nil
        ) { [weak self] status, flags, sb in
            guard status == noErr, let sb, !flags.contains(.frameDropped) else {
                if status != noErr, Host.complained.testAndSet() { log("host: encoder error \(status)") }
                stats.count("encoderSkipped")
                return
            }
            if cap > 0, CMSampleBufferGetTotalSampleSize(sb) > cap, let self {
                // Too big to cross the link quickly. The client never sees this frame, so whatever
                // is encoded next has to be a keyframe: `burstPending` makes sure of that even if a
                // newer screen frame gets there first.
                stats.count("capped")
                self.lock.lock()
                self.burstPending = true
                self.lock.unlock()
                self.q.async {
                    self.lock.lock()
                    let still = self.burstPending
                    self.lock.unlock()
                    if still { self.encode(self.lastBuffer ?? pb) }
                }
                return
            }
            let n = Host.ship(sb, to: ch)
            stats.encoded(bytes: n, nanos: DispatchTime.now().uptimeNanoseconds - t0)
        }
    }

    private static func ship(_ sb: CMSampleBuffer, to ch: Channel) -> Int {
        guard let bb = CMSampleBufferGetDataBuffer(sb),
            let fd = CMSampleBufferGetFormatDescription(sb)
        else { return 0 }
        var isKey = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false)
            as? [[CFString: Any]],
            let notSync = arr.first?[kCMSampleAttachmentKey_NotSync] as? Bool
        {
            isKey = !notSync
        }
        if isKey {
            let dims = CMVideoFormatDescriptionGetDimensions(fd)
            var w = Writer()
            w.u32(UInt32(dims.width))
            w.u32(UInt32(dims.height))
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            w.u8(UInt8(count))
            for i in 0..<count {
                var p: UnsafePointer<UInt8>?
                var n = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    fd, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                guard let p else { return 0 }
                w.u32(UInt32(n))
                w.data.append(p, count: n)
            }
            ch.send(.config, w.data)
        }
        let len = CMBlockBufferGetDataLength(bb)
        var payload = Data(count: len + 1)
        payload[0] = isKey ? 1 : 0
        payload.withUnsafeMutableBytes {
            _ = CMBlockBufferCopyDataBytes(
                bb, atOffset: 0, dataLength: len, destination: $0.baseAddress! + 1)
        }
        ch.send(.frame, payload)
        return len
    }

    private func gotFrame(_ pb: CVPixelBuffer) {
        lastBuffer = pb
        lastFrameAt = .now()
        refineLeft = 2
        encode(pb)
    }

    private func refineTick() {
        guard channel != nil, let pb = lastBuffer else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        // After a coarse replacement, keep sending until the quality floor is gone again.
        if burstAt != 0, now - burstAt < 600_000_000, qpFloor != 0 { refineLeft = max(refineLeft, 2) }
        guard forceKey || refineLeft > 0 else { return }
        let idle = now - lastFrameAt.uptimeNanoseconds
        guard idle > 120_000_000 else { return }
        if refineLeft > 0 { refineLeft -= 1 }
        encode(pb)
    }

    // MARK: - Screen capture

    private func startCapture() {
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false, onScreenWindowsOnly: true)
                let displays = content.displays
                guard !displays.isEmpty else { throw CocoaError(.fileNoSuchFile) }
                let d = displays.first { $0.displayID == targetDisplay } ?? displays[0]
                let bounds = CGDisplayBounds(d.displayID)
                let want = Double(opt.width) / Double(opt.height)
                if abs(Double(bounds.width / bounds.height) - want) > 0.01 {
                    log("host: warning: display shape differs from \(opt.width)x\(opt.height); picture gets bars and the mouse will be off. Use --size.")
                }
                let cfg = SCStreamConfiguration()
                cfg.width = opt.width
                cfg.height = opt.height
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(opt.fps))
                cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                cfg.colorSpaceName = CGColorSpace.sRGB
                cfg.showsCursor = opt.videoCursor
                cfg.queueDepth = 6
                let st = SCStream(
                    filter: SCContentFilter(display: d, excludingWindows: []),
                    configuration: cfg, delegate: self)
                try st.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
                try await st.startCapture()
                q.async { self.stream = st }
                net.async { self.displayBounds = bounds }
                if isStopped { try? await st.stopCapture() }
                log("host: capturing")
                onEvent?(.capturing)
            } catch {
                if isStopped { return }
                log("host: capture failed: \(error.localizedDescription). Retrying in 2 s.")
                onEvent?(.captureFailed(error.localizedDescription))
                q.asyncAfter(deadline: .now() + 2) { if !self.isStopped { self.startCapture() } }
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        guard sb.isValid, let pb = sb.imageBuffer else {
            stats.count("incomplete")
            return
        }
        if let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]])?.first,
            let raw = att[.status] as? Int, let status = SCFrameStatus(rawValue: raw),
            status != .complete
        {
            stats.count("incomplete")
            return
        }
        stats.count("captured")
        // Encoder fell behind (busy screen, loaded machine): the frames waiting here are already
        // old. Showing them late is worse than skipping to the newest, so skip.
        let age = CMClockGetTime(CMClockGetHostTimeClock()).seconds - sb.presentationTimeStamp.seconds
        // Never skip two in a row for long: something must keep flowing, or a busy screen freezes.
        let sinceSubmit = DispatchTime.now().uptimeNanoseconds &- lastSubmitNanos
        if age > 0.040, age < 1, sinceSubmit < 25_000_000 {
            lastBuffer = pb
            lastFrameAt = .now()
            refineLeft = 2
            stats.count("late")
            return
        }
        gotFrame(pb)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        if isStopped { return }
        log("host: capture stopped: \(error.localizedDescription). Restarting.")
        q.asyncAfter(deadline: .now() + 1) {
            self.stream = nil
            if !self.isStopped { self.startCapture() }
        }
    }

    /// Test source. FASTDESK_NOISE picks the content: unset = moving bar, "on" = alternating
    /// full-screen noise, "burst" = noise for 10 frames every 2 s, "ui" = jump between two
    /// desktop-like images every 2 s (what switching apps looks like to the encoder).
    private func patternTick() {
        var out: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(nil, opt.width, opt.height, kCVPixelFormatType_32BGRA, attrs, &out)
        guard let pb = out else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) {
            let stride = CVPixelBufferGetBytesPerRow(pb)
            let size = stride * opt.height
            let mode = ProcessInfo.processInfo.environment["FASTDESK_NOISE"] ?? ""
            let noisy = mode == "burst" ? patternFrame % 120 < 10 : mode == "on" && (patternFrame / 90) % 2 == 1
            if mode == "ui" {
                if fakeDesktops.isEmpty { fakeDesktops = [0, 1].map { Host.fakeDesktop(seed: $0, stride: stride, width: opt.width, height: opt.height) } }
                fakeDesktops[(patternFrame / 120) % 2].withUnsafeBytes { _ = memcpy(base, $0.baseAddress!, size) }
            } else if noisy {
                if noise.isEmpty {
                    noise = [UInt8](repeating: 0, count: size + 4096)
                    arc4random_buf(&noise, noise.count)
                }
                noise.withUnsafeBytes { _ = memcpy(base, $0.baseAddress! + (patternFrame * 997) % 4096, size) }
            } else {
                memset(base, 48, size)
            }
            let barW = 60
            let x = (patternFrame * 12) % max(1, opt.width - barW)
            for y in 0..<(mode == "ui" ? 40 : opt.height) {
                memset(base + y * stride + x * 4, 255, barW * 4)
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        patternFrame += 1
        gotFrame(pb)
    }

    /// Flat panels plus blocks of fine black-on-white detail, roughly like windows full of text.
    private static func fakeDesktop(seed: Int, stride: Int, width: Int, height: Int) -> [UInt8] {
        var img = [UInt8](repeating: UInt8(40 + seed * 150), count: stride * height)
        var state = UInt64(seed + 1) &* 0x9E37_79B9_7F4A_7C15
        func next(_ n: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(max(1, n)))
        }
        for i in 0..<220 {
            let w = 80 + next(900), h = 40 + next(500)
            let x0 = next(max(1, width - w)), y0 = next(max(1, height - h))
            let text = i % 2 == 0
            let c = (UInt8(next(256)), UInt8(next(256)), UInt8(next(256)))
            for y in y0..<y0 + h {
                let line = text && (y - y0) % 18 < 11
                var p = y * stride + x0 * 4
                for _ in 0..<w {
                    if text {
                        let ink = line && next(3) == 0
                        img[p] = ink ? 20 : 245
                        img[p + 1] = ink ? 20 : 245
                        img[p + 2] = ink ? 20 : 245
                    } else {
                        img[p] = c.0
                        img[p + 1] = c.1
                        img[p + 2] = c.2
                    }
                    img[p + 3] = 255
                    p += 4
                }
            }
        }
        return img
    }

    // MARK: - Network

    private func startListener() throws {
        let l = try NWListener(using: netParams(key: key), on: NWEndpoint.Port(rawValue: opt.port)!)
        l.newConnectionHandler = { [weak self] conn in
            guard let self else { return }
            let ch = Channel(conn, queue: self.io)
            ch.onMessage = { [weak self] m, d in self?.enqueue(m, d) }
            ch.onClose = { [weak self, weak ch] _ in
                self?.net.async {
                    guard let self, let ch, self.channel === ch else { return }
                    self.channel = nil
                    self.releaseInput()
                    log("host: client gone")
                    self.onEvent?(.client(nil))
                }
            }
            ch.start { [weak self] in self?.net.async {
                guard let self else { return }
                self.channel?.close("replaced")
                self.channel = ch
                self.sentCursors.removeAll()
                DispatchQueue.main.async { self.polledCursor = 0 }
                if self.opt.videoCursor { ch.send(.cursor) }
                log("host: client connected from \(conn.endpoint)")
                var from = "\(conn.endpoint)"
                if case .hostPort(let h, _) = conn.endpoint { from = "\(h)".components(separatedBy: "%")[0] }
                self.onEvent?(.client(from))
                self.q.async {
                    self.forceKey = true
                    if let pb = self.lastBuffer { self.encode(pb) }
                }
            } }
        }
        l.stateUpdateHandler = { [weak self] state in
            if case .failed(let e) = state {
                log("host: cannot listen: \(e)")
                guard let report = self?.onEvent else { exit(1) }
                report(.listenFailed("\(e)"))
            }
        }
        if opt.advertise, !opt.testPattern {
            l.service = NWListener.Service(name: Foundation.Host.current().localizedName ?? "Mac", type: bonjourType)
        }
        l.start(queue: net)
        listener = l
    }

    // MARK: - Input (runs on `net`)

    /// Called on `io`. Hands the message to `net` without ever waiting for it.
    private func enqueue(_ m: Msg, _ d: Data) {
        lock.lock()
        inbox.append((m, d))
        let n = inbox.count
        let start = !draining
        if start { draining = true }
        lock.unlock()
        stats.peak("backlog", Double(n))
        if start { net.async { self.drain() } }
    }

    private func drain() {
        func isMove(_ e: (Msg, Data)) -> Bool { e.0 == .mouse && e.1.first == 0 }
        while true {
            lock.lock()
            let batch = inbox
            inbox.removeAll(keepingCapacity: true)
            if batch.isEmpty { draining = false }
            lock.unlock()
            if batch.isEmpty { return }
            for (i, e) in batch.enumerated() {
                // Fallen behind: of a run of pointer moves only the last one matters.
                if isMove(e), i + 1 < batch.count, isMove(batch[i + 1]) { continue }
                let t0 = DispatchTime.now().uptimeNanoseconds
                handle(e.0, e.1)
                stats.peak("inputMs", Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
            }
        }
    }

    private func handle(_ m: Msg, _ d: Data) {
        var r = Reader(d)
        switch m {
        case .needKey:
            q.async {
                self.forceKey = true
                if let pb = self.lastBuffer { self.encode(pb) }
            }
        case .mouse:
            let kind = r.u8()
            let button = r.u8()
            let clicks = r.u8()
            let x = CGFloat(r.f32())
            let y = CGFloat(r.f32())
            guard !opt.testPattern, displayBounds.width > 0 else { return }
            mouse(kind: kind, button: button, clicks: clicks, x: x, y: y)
        case .scroll:
            let dx = r.i32()
            let dy = r.i32()
            let precise = r.u8() != 0
            guard !opt.testPattern else { return }
            CGEvent(
                scrollWheelEvent2Source: eventSource, units: precise ? .pixel : .line,
                wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)?.post(tap: .cghidEventTap)
        case .key:
            let code = r.u16()
            let down = r.u8() != 0
            let flags = r.u64()
            guard !opt.testPattern else { return }
            key(code: code, down: down, flags: flags)
        case .clipboard:
            guard !opt.testPattern else { return }
            setClipboard(d)
        default: break
        }
    }

    private func mouse(kind: UInt8, button: UInt8, clicks: UInt8, x: CGFloat, y: CGFloat) {
        let b = displayBounds
        let pt = CGPoint(
            x: b.minX + min(max(x, 0), 1) * (b.width - 1),
            y: b.minY + min(max(y, 0), 1) * (b.height - 1))
        let type: CGEventType
        switch kind {
        case 1:
            buttonsDown.insert(button)
            type = button == 0 ? .leftMouseDown : button == 1 ? .rightMouseDown : .otherMouseDown
        case 2:
            buttonsDown.remove(button)
            type = button == 0 ? .leftMouseUp : button == 1 ? .rightMouseUp : .otherMouseUp
        default:
            if buttonsDown.contains(0) {
                type = .leftMouseDragged
            } else if buttonsDown.contains(1) {
                type = .rightMouseDragged
            } else if !buttonsDown.isEmpty {
                type = .otherMouseDragged
            } else {
                type = .mouseMoved
            }
        }
        let cgButton: CGMouseButton
        if kind == 0 {
            cgButton = buttonsDown.contains(0) ? .left : buttonsDown.contains(1) ? .right : .left
        } else {
            cgButton = CGMouseButton(rawValue: UInt32(button)) ?? .left
        }
        guard
            let e = CGEvent(
                mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: pt,
                mouseButton: cgButton)
        else { return }
        if kind != 0 { e.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clicks))) }
        e.post(tap: .cghidEventTap)
    }

    private static let modifierCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]

    private func key(code: UInt16, down: Bool, flags: UInt64) {
        guard let e = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: down)
        else { return }
        if Host.modifierCodes.contains(code) { e.type = .flagsChanged }
        e.flags = CGEventFlags(rawValue: flags)
        if down { keysDown.insert(code) } else { keysDown.remove(code) }
        e.post(tap: .cghidEventTap)
    }

    /// Client vanished: let go of anything it was holding, so no key or button stays stuck.
    private func releaseInput() {
        guard !opt.testPattern else { return }
        for code in keysDown { key(code: code, down: false, flags: 0) }
        keysDown.removeAll()
        let pos = CGEvent(source: nil)?.location ?? .zero
        for b in buttonsDown {
            let type: CGEventType = b == 0 ? .leftMouseUp : b == 1 ? .rightMouseUp : .otherMouseUp
            CGEvent(
                mouseEventSource: eventSource, mouseType: type, mouseCursorPosition: pos,
                mouseButton: CGMouseButton(rawValue: UInt32(b)) ?? .left)?.post(tap: .cghidEventTap)
        }
        buttonsDown.removeAll()
    }
}
