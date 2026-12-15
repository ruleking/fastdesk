import AVFoundation
import AppKit
import CoreMedia
import Network

struct ClientOptions {
    var host = ""
    var port: UInt16 = 7878
    var fullscreen = false
    var grab = true  // send system shortcuts (Cmd+Tab, Cmd+Space, ...) to the remote Mac
    var stats = false
}

private let modifierMasks: [UInt16: CGEventFlags] = [
    54: .maskCommand, 55: .maskCommand, 56: .maskShift, 60: .maskShift,
    58: .maskAlternate, 61: .maskAlternate, 59: .maskControl, 62: .maskControl,
    57: .maskAlphaShift, 63: .maskSecondaryFn,
]

final class VideoView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()
    weak var client: Client?
    var videoSize = CGSize(width: 3440, height: 1440)
    private var pointer = NSCursor.arrow
    private var scrollX = 0.0, scrollY = 0.0

    private lazy var blankCursor: NSCursor = {
        let img = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in true }
        return NSCursor(image: img, hotSpot: .zero)
    }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        layer = displayLayer
        wantsLayer = true
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: pointer)
    }

    /// nil = the pointer is drawn in the video, so hide ours.
    func setPointer(_ c: NSCursor?) {
        pointer = c ?? blankCursor
        window?.invalidateCursorRects(for: self)
        guard let w = window, w.isKeyWindow else { return }
        if bounds.contains(convert(w.mouseLocationOutsideOfEventStream, from: nil)) { pointer.set() }
    }

    private func point(_ e: NSEvent) -> (Float, Float) {
        let p = convert(e.locationInWindow, from: nil)
        let r = AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
        guard r.width > 1, r.height > 1 else { return (0, 0) }
        let x = min(max((p.x - r.minX) / r.width, 0), 1)
        let y = min(max(1 - (p.y - r.minY) / r.height, 0), 1)
        return (Float(x), Float(y))
    }

    private func mouse(_ kind: UInt8, _ e: NSEvent) {
        let (x, y) = point(e)
        var w = Writer()
        w.u8(kind)
        w.u8(UInt8(clamping: e.buttonNumber))
        w.u8(kind == 0 ? 0 : UInt8(clamping: e.clickCount))
        w.f32(x)
        w.f32(y)
        client?.send(.mouse, w.data)
    }

    override func mouseMoved(with e: NSEvent) { mouse(0, e) }
    override func mouseDragged(with e: NSEvent) { mouse(0, e) }
    override func rightMouseDragged(with e: NSEvent) { mouse(0, e) }
    override func otherMouseDragged(with e: NSEvent) { mouse(0, e) }
    override func mouseDown(with e: NSEvent) { mouse(1, e) }
    override func rightMouseDown(with e: NSEvent) { mouse(1, e) }
    override func otherMouseDown(with e: NSEvent) { mouse(1, e) }
    override func mouseUp(with e: NSEvent) { mouse(2, e) }
    override func rightMouseUp(with e: NSEvent) { mouse(2, e) }
    override func otherMouseUp(with e: NSEvent) { mouse(2, e) }

    override func scrollWheel(with e: NSEvent) {
        scrollX += e.scrollingDeltaX
        scrollY += e.scrollingDeltaY
        let dx = Int32(scrollX.rounded(.towardZero))
        let dy = Int32(scrollY.rounded(.towardZero))
        guard dx != 0 || dy != 0 else { return }
        scrollX -= Double(dx)
        scrollY -= Double(dy)
        var w = Writer()
        w.i32(dx)
        w.i32(dy)
        w.u8(e.hasPreciseScrollingDeltas ? 1 : 0)
        client?.send(.scroll, w.data)
    }

    // Keyboard path used when the event tap is off (no Accessibility permission, or grab disabled).
    private func flags(_ e: NSEvent) -> CGEventFlags {
        e.cgEvent?.flags ?? CGEventFlags(rawValue: UInt64(e.modifierFlags.rawValue))
    }
    override func keyDown(with e: NSEvent) { _ = client?.key(.keyDown, e.keyCode, flags(e)) }
    override func keyUp(with e: NSEvent) { _ = client?.key(.keyUp, e.keyCode, flags(e)) }
    override func flagsChanged(with e: NSEvent) { _ = client?.key(.flagsChanged, e.keyCode, flags(e)) }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard let client, window?.isKeyWindow == true, e.type == .keyDown else { return false }
        // AppKit never delivers the key-up of a Command shortcut, so send both halves here.
        if client.key(.keyDown, e.keyCode, flags(e)) { _ = client.key(.keyUp, e.keyCode, flags(e)) }
        return true
    }
}

final class Client: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let opt: ClientOptions
    private let keys: [String]
    private var attempt = 0
    private var window: NSWindow!
    private let view = VideoView(frame: NSRect(x: 0, y: 0, width: 1720, height: 720))
    private var channel: Channel?
    private var format: CMVideoFormatDescription?
    private var waitingForKey = true
    private var held = Set<UInt16>()
    private var grabEnabled: Bool
    fileprivate var tap: CFMachPort?
    private var frames = 0, bytes = 0  // guarded by countLock
    private let countLock = NSLock()
    private var showMax: UInt64 = 0, gapMax: UInt64 = 0, lastFrameNanos: UInt64 = 0  // countLock
    // Video arrives and is decoded on this queue, so a busy UI thread cannot hold up the picture.
    private let netQ = DispatchQueue(label: "fastdesk.client.net")
    private lazy var renderer = view.displayLayer.sampleBufferRenderer
    private var status = "connecting…"
    private var warned = false
    private var pointers: [UInt64: NSCursor] = [:]
    private var clipCount = NSPasteboard.general.changeCount
    private var clipText = ""  // last text sent or received, so it is not echoed back

    /// Keys are tried in turn until one is accepted.
    init(options: ClientOptions, keys: [String]) {
        opt = options
        self.keys = keys
        grabEnabled = options.grab
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        view.client = self
        _ = renderer
        window = NSWindow(
            contentRect: view.frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.contentAspectRatio = view.videoSize
        window.contentView = view
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("fastdesk")
        window.makeFirstResponder(view)
        if ProcessInfo.processInfo.environment["FASTDESK_NOACTIVATE"] != nil {
            window.orderFront(nil)
        } else {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        if opt.fullscreen { window.toggleFullScreen(nil) }
        if opt.grab { installTap() }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.clipTick() }
        updateTitle()
        connect()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
    func windowDidResignKey(_ note: Notification) { releaseKeys() }
    func applicationDidResignActive(_ note: Notification) { releaseKeys() }

    // MARK: - Network

    private func connect() {
        let conn = NWConnection(
            host: NWEndpoint.Host(opt.host), port: NWEndpoint.Port(rawValue: opt.port)!,
            using: netParams(key: keys[attempt % keys.count]))
        attempt += 1
        let ch = Channel(conn, queue: netQ)
        ch.onMessage = { [weak self] m, d in self?.handle(m, d) }
        ch.onClose = { [weak self] reason in
            guard let self else { return }
            self.format = nil
            self.waitingForKey = true
            DispatchQueue.main.async {
            if self.opt.stats { log("client: connection ended: \(reason)") }
            if !self.warned, self.attempt >= self.keys.count {
                log("client: no connection (\(reason)). Check host is running, IP, and key. Retrying.")
                self.warned = true
            }
            self.channel = nil
            self.held.removeAll()
            self.pointers.removeAll()
            self.status = "reconnecting…"
            self.updateTitle()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.connect() }
            }
        }
        ch.start { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.channel = ch
                self.warned = false
                self.attempt -= 1  // this key works, keep using it
                self.status = "connected"
                self.updateTitle()
                log("client: connected to \(self.opt.host)")
            }
        }
    }

    func send(_ m: Msg, _ d: Data = Data()) { channel?.send(m, d) }

    private func handle(_ m: Msg, _ d: Data) {
        switch m {
        case .config: configure(d)
        case .frame: frame(d)
        case .cursor: DispatchQueue.main.async { self.cursor(d) }
        case .clipboard: DispatchQueue.main.async { self.setClipboard(d) }
        default: break
        }
    }

    // MARK: - Video

    private func configure(_ d: Data) {
        var r = Reader(d)
        let w = Int(r.u32())
        let h = Int(r.u32())
        let count = Int(r.u8())
        var sets: [Data] = []
        for _ in 0..<count { sets.append(r.bytes(Int(r.u32()))) }
        guard count > 0, !sets.contains(where: { $0.isEmpty }) else { return }

        let ptrs: [UnsafeMutablePointer<UInt8>] = sets.map {
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: $0.count)
            $0.copyBytes(to: p, count: $0.count)
            return p
        }
        defer { ptrs.forEach { $0.deallocate() } }
        var fd: CMFormatDescription?
        let st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: nil, parameterSetCount: sets.count,
            parameterSetPointers: ptrs.map { UnsafePointer($0) },
            parameterSetSizes: sets.map { $0.count },
            nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fd)
        guard st == noErr, let fd else {
            log("client: bad video config (\(st))")
            return
        }
        format = fd
        let size = CGSize(width: w, height: h)
        DispatchQueue.main.async {
            if size != self.view.videoSize, w > 0, h > 0 {
                self.view.videoSize = size
                self.window.contentAspectRatio = size
            }
        }
    }

    private func cursor(_ d: Data) {
        guard !d.isEmpty else {
            view.setPointer(nil)
            return
        }
        var r = Reader(d)
        let id = r.u64()
        if r.remaining > 0 {
            let hot = NSPoint(x: CGFloat(r.f32()), y: CGFloat(r.f32()))
            let size = NSSize(width: CGFloat(r.f32()), height: CGFloat(r.f32()))
            guard size.width >= 1, size.height >= 1, size.width <= 256, size.height <= 256,
                let img = NSImage(data: r.bytes(r.remaining))
            else { return }
            img.size = size
            pointers[id] = NSCursor(image: img, hotSpot: hot)
        }
        if let p = pointers[id] { view.setPointer(p) }
    }

    private func frame(_ d: Data) {
        guard let fd = format, d.count > 1 else { return }
        let isKey = d[d.startIndex] & 1 != 0
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            if !waitingForKey {
                waitingForKey = true
                DispatchQueue.main.async { self.send(.needKey) }
            }
        }
        if waitingForKey && !isKey { return }
        waitingForKey = false

        let n = d.count - 1
        var bb: CMBlockBuffer?
        guard
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: n,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                dataLength: n, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &bb) == noErr,
            let bb
        else { return }
        d.withUnsafeBytes {
            _ = CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress! + 1, blockBuffer: bb, offsetIntoDestination: 0, dataLength: n)
        }
        var sb: CMSampleBuffer?
        var size = n
        guard
            CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault, dataBuffer: bb, formatDescription: fd,
                sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb) == noErr,
            let sb
        else { return }
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
            CFArrayGetCount(arr) > 0
        {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        renderer.enqueue(sb)
        let t1 = DispatchTime.now().uptimeNanoseconds
        countLock.lock()
        frames += 1
        bytes += n
        showMax = max(showMax, t1 - t0)
        if lastFrameNanos != 0 { gapMax = max(gapMax, t0 - lastFrameNanos) }
        lastFrameNanos = t0
        countLock.unlock()
    }

    /// Copy on this Mac, paste on the remote: sent when it changes while the window has focus,
    /// or as soon as the window gets focus.
    private func clipTick() {
        let pb = NSPasteboard.general
        guard channel != nil, focused, pb.changeCount != clipCount else { return }
        clipCount = pb.changeCount
        guard let s = pb.string(forType: .string), !s.isEmpty, s != clipText, s.utf8.count <= 1_000_000
        else { return }
        clipText = s
        send(.clipboard, Data(s.utf8))
    }

    private func setClipboard(_ d: Data) {
        guard let s = String(data: d, encoding: .utf8), !s.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
        clipText = s
        clipCount = pb.changeCount
    }

    private func tick() {
        countLock.lock()
        let (f, b) = (frames, bytes)
        let (show, gap) = (Double(showMax) / 1e6, Double(gapMax) / 1e6)
        frames = 0
        bytes = 0
        showMax = 0
        gapMax = 0
        countLock.unlock()
        let line = String(format: "%d fps, %.1f Mbit/s", f, Double(b) * 8 / 1e6)
        if opt.stats {
            let r = renderer
            let err = r.status == .failed ? " DECODER FAILED \(r.error.map { "\($0)" } ?? "")" : ""
            let recv = Double(channel?.takeMaxRecvNanos() ?? 0) / 1e6
            log(String(format: "client: %@, %@, hand-to-decoder max %.1f ms, frame arrival max %.0f ms, longest gap %.0f ms%@", status, line, show, recv, gap, err))
        }
        updateTitle(line)
    }

    private func updateTitle(_ rate: String? = nil) {
        var t = "fastdesk — \(opt.host) — \(status)"
        if let rate, channel != nil { t += " — \(rate)" }
        if tap != nil && !grabEnabled { t += " — shortcuts local" }
        window?.title = t
    }

    // MARK: - Keyboard

    /// Returns true when the key was consumed (sent to the remote Mac or handled as a local hotkey).
    func key(_ type: CGEventType, _ code: UInt16, _ flags: CGEventFlags) -> Bool {
        // Ctrl+Option+Cmd + F / G / Q stay local.
        let hot: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
        if flags.isSuperset(of: hot), type == .keyDown || type == .keyUp {
            switch code {
            case 3, 5, 12:
                if type == .keyDown { localHotkey(code) }
                return true
            default: break
            }
        }
        // Ctrl+Left / Ctrl+Right stay on this Mac, to switch Spaces here.
        let mods = flags.intersection([.maskControl, .maskCommand, .maskAlternate, .maskShift])
        if mods == .maskControl, code == 123 || code == 124, type != .flagsChanged { return false }
        guard channel != nil else { return false }
        let down: Bool
        switch type {
        case .keyDown: down = true
        case .keyUp: down = false
        case .flagsChanged:
            guard let mask = modifierMasks[code] else { return false }
            down = flags.contains(mask)
        default: return false
        }
        if down { held.insert(code) } else { held.remove(code) }
        var w = Writer()
        w.u16(code)
        w.u8(down ? 1 : 0)
        w.u64(flags.rawValue)
        send(.key, w.data)
        return true
    }

    private func localHotkey(_ code: UInt16) {
        switch code {
        case 3: window.toggleFullScreen(nil)  // F
        case 5:  // G
            grabEnabled.toggle()
            updateTitle()
        case 12: NSApp.terminate(nil)  // Q
        default: break
        }
    }

    /// Focus left the window: release whatever is held so nothing sticks on the remote Mac.
    private func releaseKeys() {
        guard channel != nil else {
            held.removeAll()
            return
        }
        for code in held {
            var w = Writer()
            w.u16(code)
            w.u8(0)
            w.u64(0)
            send(.key, w.data)
        }
        held.removeAll()
    }

    fileprivate var focused: Bool { NSApp.isActive && window.isKeyWindow }
    fileprivate var grabbing: Bool { grabEnabled && channel != nil }

    private func installTap() {
        let mask =
            (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(mask), callback: tapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else {
            log("client: system shortcuts (Cmd+Tab etc.) stay on this Mac. To send them to the remote,")
            log("        allow your terminal app in System Settings > Privacy & Security > Accessibility, then restart.")
            return
        }
        let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }
}

private func tapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    let pass = Unmanaged.passUnretained(event)
    guard let refcon else { return pass }
    let c = Unmanaged<Client>.fromOpaque(refcon).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let t = c.tap { CGEvent.tapEnable(tap: t, enable: true) }
        return pass
    }
    guard c.focused, c.grabbing else { return pass }
    let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
    return c.key(type, code, event.flags) ? nil : pass
}
