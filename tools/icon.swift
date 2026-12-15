// Draws the app icon. Usage: swift tools/icon.swift out.png
import AppKit

let size = 1024.0
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// Rounded square, inset the way macOS icons are.
let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
NSGradient(colors: [NSColor(red: 0.13, green: 0.16, blue: 0.24, alpha: 1), NSColor(red: 0.05, green: 0.06, blue: 0.10, alpha: 1)])!
    .draw(in: tile, angle: -90)

// A screen with a stand.
NSColor.white.setStroke()
let screen = NSBezierPath(roundedRect: NSRect(x: 250, y: 400, width: 524, height: 330), xRadius: 36, yRadius: 36)
screen.lineWidth = 34
screen.stroke()
NSColor.white.setFill()
NSBezierPath(roundedRect: NSRect(x: 482, y: 318, width: 60, height: 84), xRadius: 8, yRadius: 8).fill()
NSBezierPath(roundedRect: NSRect(x: 392, y: 288, width: 240, height: 36), xRadius: 18, yRadius: 18).fill()

// A bolt on the screen: fast.
let bolt = NSBezierPath()
for (i, p) in [(545, 690), (440, 560), (505, 560), (475, 440), (585, 580), (518, 580)].enumerated() {
    let pt = NSPoint(x: p.0, y: p.1)
    if i == 0 { bolt.move(to: pt) } else { bolt.line(to: pt) }
}
bolt.close()
NSColor(red: 1.0, green: 0.80, blue: 0.20, alpha: 1).setFill()
bolt.fill()

NSGraphicsContext.current?.flushGraphics()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
