// Renders the 1024px app icon PNG: swift make_icon.swift <out.png>
// Drawn entirely with paths (no SF Symbols — Apple's license doesn't allow them in app icons).
import AppKit

let size = 1024.0
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// Background tile
let inset = size * 0.1
let tile = NSRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
let shape = NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225)
NSGradient(starting: NSColor(calibratedRed: 0.20, green: 0.78, blue: 0.62, alpha: 1),
           ending: NSColor(calibratedRed: 0.10, green: 0.42, blue: 0.80, alpha: 1))!
    .draw(in: shape, angle: -90)

NSColor.white.setStroke()
NSColor.white.setFill()

// Camera viewfinder corners
let frame = tile.insetBy(dx: 150, dy: 150)
let arm = 95.0
let corners = NSBezierPath()
corners.lineWidth = 34
corners.lineCapStyle = .round
corners.lineJoinStyle = .round
for (x, y, dx, dy) in [(frame.minX, frame.minY, 1.0, 1.0), (frame.maxX, frame.minY, -1.0, 1.0),
                       (frame.minX, frame.maxY, 1.0, -1.0), (frame.maxX, frame.maxY, -1.0, -1.0)] {
    corners.move(to: NSPoint(x: x, y: y + dy * arm))
    corners.line(to: NSPoint(x: x, y: y))
    corners.line(to: NSPoint(x: x + dx * arm, y: y))
}
corners.stroke()

// Head
let cx = size / 2
let headR = 92.0
let headY = 625.0
NSBezierPath(ovalIn: NSRect(x: cx - headR, y: headY - headR, width: headR * 2, height: headR * 2)).fill()

// Shoulders: a wide arch under the head
let shoulders = NSBezierPath()
shoulders.lineWidth = 58
shoulders.lineCapStyle = .round
let shoulderY = 440.0
let halfWidth = 185.0
shoulders.move(to: NSPoint(x: cx - halfWidth, y: shoulderY - 50))
shoulders.curve(to: NSPoint(x: cx, y: shoulderY + 70),
                controlPoint1: NSPoint(x: cx - halfWidth, y: shoulderY + 40),
                controlPoint2: NSPoint(x: cx - 100, y: shoulderY + 70))
shoulders.curve(to: NSPoint(x: cx + halfWidth, y: shoulderY - 50),
                controlPoint1: NSPoint(x: cx + 100, y: shoulderY + 70),
                controlPoint2: NSPoint(x: cx + halfWidth, y: shoulderY + 40))
shoulders.stroke()

// Level line through the shoulders (the "good posture" guide)
let level = NSBezierPath()
level.lineWidth = 14
level.lineCapStyle = .round
level.setLineDash([28, 26], count: 2, phase: 0)
level.move(to: NSPoint(x: frame.minX + 40, y: shoulderY + 70))
level.line(to: NSPoint(x: frame.maxX - 40, y: shoulderY + 70))
NSColor.white.withAlphaComponent(0.55).setStroke()
level.stroke()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
