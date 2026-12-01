import AppKit

// Code-drawn plasmid mark; deterministic vector geometry, no external assets.
let destination = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
for size in [16, 32, 64, 128, 256, 512, 1024] {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let scale = CGFloat(size) / 1024
    let transform = NSAffineTransform()
    transform.scale(by: scale)
    transform.concat()
    let plate = NSBezierPath(roundedRect: NSRect(x: 52, y: 52, width: 920, height: 920), xRadius: 210, yRadius: 210)
    NSGradient(starting: NSColor(red: 0.12, green: 0.29, blue: 0.32, alpha: 1), ending: NSColor(red: 0.04, green: 0.12, blue: 0.19, alpha: 1))!.draw(in: plate, angle: 80)
    let ring = NSBezierPath(ovalIn: NSRect(x: 246, y: 246, width: 532, height: 532))
    ring.lineWidth = 58
    NSColor(red: 0.38, green: 0.87, blue: 0.73, alpha: 1).setStroke()
    ring.stroke()
    let feature = NSBezierPath()
    feature.appendArc(withCenter: NSPoint(x: 512, y: 512), radius: 266, startAngle: 30, endAngle: 108)
    feature.lineWidth = 90
    feature.lineCapStyle = .butt
    NSColor(red: 0.94, green: 0.73, blue: 0.38, alpha: 1).setStroke()
    feature.stroke()
    let origin = NSBezierPath(ovalIn: NSRect(x: 473, y: 473, width: 78, height: 78))
    NSColor.white.withAlphaComponent(0.9).setFill()
    origin.fill()
    NSGraphicsContext.restoreGraphicsState()
    let data = bitmap.representation(using: .png, properties: [:])!
    let filenames: [String]
    switch size {
    case 16: filenames = ["icon_16x16.png"]
    case 32: filenames = ["icon_16x16@2x.png", "icon_32x32.png"]
    case 64: filenames = ["icon_32x32@2x.png"]
    case 128: filenames = ["icon_128x128.png"]
    case 256: filenames = ["icon_128x128@2x.png", "icon_256x256.png"]
    case 512: filenames = ["icon_256x256@2x.png", "icon_512x512.png"]
    default: filenames = ["icon_512x512@2x.png"]
    }
    for filename in filenames { try data.write(to: destination.appendingPathComponent(filename)) }
}
