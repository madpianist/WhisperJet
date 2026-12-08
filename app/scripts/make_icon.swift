// Renders the app icon (1024 px PNG): a waveform in two speaker colours on a dark gradient.
// Usage: swift scripts/make_icon.swift out.png
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// macOS icon grid: 824 px rounded square centred in 1024, corner radius ~185.
let inset: CGFloat = 100
let tile = NSRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
let shape = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
NSGraphicsContext.current?.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowBlurRadius = 24
shadow.shadowOffset = NSSize(width: 0, height: -10)
shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
shadow.set()
NSColor.black.setFill()
shape.fill()
NSGraphicsContext.current?.restoreGraphicsState()
NSGradient(colors: [
    NSColor(red: 0.07, green: 0.09, blue: 0.20, alpha: 1),
    NSColor(red: 0.10, green: 0.26, blue: 0.40, alpha: 1),
])!.draw(in: shape, angle: 90)

// Waveform: bars whose heights follow two overlapping "voices".
let bars = 17
let barW: CGFloat = 26
let gap: CGFloat = 14
let total = CGFloat(bars) * barW + CGFloat(bars - 1) * gap
let x0 = (size - total) / 2
let mid = size / 2
let heights: [CGFloat] = [70, 130, 210, 300, 230, 160, 260, 380, 300, 200, 330, 450, 360, 250, 170, 110, 60]
for i in 0..<bars {
    let h = heights[i]
    let r = NSRect(x: x0 + CGFloat(i) * (barW + gap), y: mid - h / 2, width: barW, height: h)
    let color = i < 9
        ? NSColor(red: 0.95, green: 0.97, blue: 1.0, alpha: 1)
        : NSColor(red: 1.0, green: 0.72, blue: 0.30, alpha: 1)
    color.setFill()
    NSBezierPath(roundedRect: r, xRadius: barW / 2, yRadius: barW / 2).fill()
}
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
