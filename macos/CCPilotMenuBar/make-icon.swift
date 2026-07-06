// Generates AppIcon.icns for CCPilotMenuBar: an indigo squircle with a white
// shield + checkmark. Run:  swift make-icon.swift  (then iconutil is invoked).
// Uses custom Bézier paths (not SF Symbols) so it renders reliably offscreen.
import AppKit
import Foundation

let bg1 = NSColor(calibratedRed: 0.31, green: 0.38, blue: 0.96, alpha: 1)
let bg2 = NSColor(calibratedRed: 0.17, green: 0.22, blue: 0.72, alpha: 1)

func shieldPath(in r: NSRect) -> NSBezierPath {
    let w = r.width, h = r.height, x = r.minX, y = r.minY
    let p = NSBezierPath()
    p.move(to: NSPoint(x: x + w * 0.5, y: y + h * 0.98))
    p.line(to: NSPoint(x: x + w * 0.95, y: y + h * 0.78))
    p.line(to: NSPoint(x: x + w * 0.95, y: y + h * 0.44))
    p.curve(to: NSPoint(x: x + w * 0.5, y: y + h * 0.02),
            controlPoint1: NSPoint(x: x + w * 0.95, y: y + h * 0.18),
            controlPoint2: NSPoint(x: x + w * 0.72, y: y + h * 0.05))
    p.curve(to: NSPoint(x: x + w * 0.05, y: y + h * 0.44),
            controlPoint1: NSPoint(x: x + w * 0.28, y: y + h * 0.05),
            controlPoint2: NSPoint(x: x + w * 0.05, y: y + h * 0.18))
    p.line(to: NSPoint(x: x + w * 0.05, y: y + h * 0.78))
    p.close()
    return p
}

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: s, height: s)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)!

    // Rounded-rect (squircle-ish) background with a vertical gradient.
    let inset = s * 0.07
    let bgRect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let bgPath = NSBezierPath(roundedRect: bgRect,
                              xRadius: (s - 2 * inset) * 0.2237,
                              yRadius: (s - 2 * inset) * 0.2237)
    NSGradient(starting: bg1, ending: bg2)!.draw(in: bgPath, angle: -90)

    // White shield.
    let sw = s * 0.5, sh = s * 0.56
    let sr = NSRect(x: (s - sw) / 2, y: (s - sh) / 2 + s * 0.02, width: sw, height: sh)
    NSColor.white.setFill()
    shieldPath(in: sr).fill()

    // Indigo checkmark inside the shield.
    let cx = sr.minX, cy = sr.minY, cw = sr.width, ch = sr.height
    let check = NSBezierPath()
    check.lineWidth = sw * 0.14
    check.lineCapStyle = .round
    check.lineJoinStyle = .round
    check.move(to: NSPoint(x: cx + cw * 0.30, y: cy + ch * 0.52))
    check.line(to: NSPoint(x: cx + cw * 0.44, y: cy + ch * 0.38))
    check.line(to: NSPoint(x: cx + cw * 0.72, y: cy + ch * 0.66))
    bg2.setStroke()
    check.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let sizes: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]

let dir = "AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
for (name, px) in sizes {
    try! render(px).write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
}
print("wrote \(sizes.count) PNGs to \(dir)/")
