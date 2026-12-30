import AppKit

// Usage: swift tools/make-icon.swift <output png path>
// Draws the 1024x1024 app icon master from plain shapes.

let size: CGFloat = 1024
guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write("An output path is required.\n".data(using: .utf8)!)
    exit(2)
}

guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
    exit(1)
}

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context

let inset: CGFloat = 100
let plate = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
let shape = NSBezierPath(roundedRect: plate, xRadius: 185, yRadius: 185)
let gradient = NSGradient(starting: NSColor(calibratedRed: 0.24, green: 0.52, blue: 0.98, alpha: 1),
                          ending: NSColor(calibratedRed: 0.10, green: 0.27, blue: 0.78, alpha: 1))
gradient?.draw(in: shape, angle: -90)

NSColor.white.set()
let center = NSPoint(x: size / 2, y: size / 2)

// Phone body
let body = NSRect(x: center.x - 105, y: center.y - 180, width: 210, height: 360)
let phone = NSBezierPath(roundedRect: body, xRadius: 44, yRadius: 44)
phone.lineWidth = 34
phone.stroke()

// Cable
let cable = NSBezierPath()
cable.move(to: NSPoint(x: center.x, y: body.minY - 17))
cable.line(to: NSPoint(x: center.x, y: body.minY - 110))
cable.lineWidth = 34
cable.lineCapStyle = .round
cable.stroke()

// Signal arcs
for radius in [CGFloat(215), CGFloat(295)] {
    for (start, end) in [(CGFloat(-32), CGFloat(32)), (CGFloat(148), CGFloat(212))] {
        let arc = NSBezierPath()
        arc.appendArc(withCenter: center, radius: radius, startAngle: start, endAngle: end)
        arc.lineWidth = 30
        arc.lineCapStyle = .round
        arc.stroke()
    }
}

NSGraphicsContext.restoreGraphicsState()

guard let png = bitmap.representation(using: .png, properties: [:]) else { exit(1) }
try png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
