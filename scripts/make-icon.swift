// Draws the app icon. Usage: swift scripts/make-icon.swift <output.iconset>
import AppKit

func color(_ hex: Int, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func shadow(_ alpha: CGFloat, blur: CGFloat, y: CGFloat, scale: CGFloat) {
    let shadow = NSShadow() // shadows ignore the current transform, hence scale
    shadow.shadowColor = .black.withAlphaComponent(alpha)
    shadow.shadowBlurRadius = blur * scale
    shadow.shadowOffset = NSSize(width: 0, height: y * scale)
    shadow.set()
}

/// Draws on a 1024-point canvas, origin at bottom left.
func draw(scale: CGFloat) {
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186)
    NSGraphicsContext.saveGraphicsState()
    shadow(0.3, blur: 24, y: -10, scale: scale)
    color(0x1B2A4A).setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: color(0x34507F), ending: color(0x131C33))!.draw(in: tile, angle: -90)

    // Swipe arrows
    color(0x35E0C2).setStroke()
    for (x, direction) in [(CGFloat(236), CGFloat(-1)), (788, 1)] {
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: x - 28 * direction, y: 582))
        arrow.line(to: NSPoint(x: x + 28 * direction, y: 512))
        arrow.line(to: NSPoint(x: x - 28 * direction, y: 442))
        arrow.lineWidth = 40
        arrow.lineCapStyle = .round
        arrow.lineJoinStyle = .round
        arrow.stroke()
    }

    // Body, with the thumb rest flaring out on the left
    let body = NSBezierPath()
    body.move(to: NSPoint(x: 530, y: 790))
    body.curve(to: NSPoint(x: 684, y: 600), controlPoint1: NSPoint(x: 640, y: 790), controlPoint2: NSPoint(x: 684, y: 710))
    body.curve(to: NSPoint(x: 530, y: 234), controlPoint1: NSPoint(x: 684, y: 400), controlPoint2: NSPoint(x: 660, y: 234))
    body.curve(to: NSPoint(x: 336, y: 400), controlPoint1: NSPoint(x: 420, y: 234), controlPoint2: NSPoint(x: 336, y: 290))
    body.curve(to: NSPoint(x: 388, y: 600), controlPoint1: NSPoint(x: 336, y: 490), controlPoint2: NSPoint(x: 388, y: 500))
    body.curve(to: NSPoint(x: 530, y: 790), controlPoint1: NSPoint(x: 388, y: 710), controlPoint2: NSPoint(x: 430, y: 790))
    body.close()
    NSGraphicsContext.saveGraphicsState()
    shadow(0.45, blur: 40, y: -18, scale: scale)
    color(0xE6EBF3).setFill()
    body.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: color(0xFFFFFF), ending: color(0xC9D2E0))!.draw(in: body, angle: -90)

    // Button split and wheel
    let split = NSBezierPath()
    split.move(to: NSPoint(x: 536, y: 790))
    split.line(to: NSPoint(x: 536, y: 560))
    split.lineWidth = 10
    color(0x9AA7BC).setStroke()
    split.stroke()
    color(0x24324F).setFill()
    NSBezierPath(roundedRect: NSRect(x: 510, y: 610, width: 52, height: 118), xRadius: 26, yRadius: 26).fill()

    // Thumb button
    let thumb = NSBezierPath(ovalIn: NSRect(x: -44, y: -74, width: 88, height: 148))
    thumb.transform(using: AffineTransform(rotationByDegrees: -14))
    thumb.transform(using: AffineTransform(translationByX: 414, byY: 408))
    color(0x12C9A9).setFill()
    thumb.fill()
}

let output = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for factor in [1, 2] {
        let pixels = points * factor
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let scale = CGFloat(pixels) / 1024
        NSGraphicsContext.current!.cgContext.scaleBy(x: scale, y: scale)
        draw(scale: scale)
        let name = "icon_\(points)x\(points)\(factor == 2 ? "@2x" : "").png"
        try rep.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name))
    }
}
