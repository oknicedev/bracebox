// Draws BraceBox's artwork with Core Graphics.
//   swift draw.swift icon <out.png>    1024×1024 app icon master
import AppKit

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: a)
}

func gradient(_ colors: [CGColor]) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil)!
}

let night: UInt32 = 0x03211F, deep: UInt32 = 0x011513, pink: UInt32 = 0xFF2FB9
let teal: UInt32 = 0x12C9B6, amber: UInt32 = 0xFFB627, ink: UInt32 = 0xE6FFF8

/// One curly brace as a stroked path on a 100-unit box (x 0…40, y 0…100, y up), facing left.
func bracePath(_ x: CGFloat, _ y: CGFloat, _ u: CGFloat, mirrored: Bool) -> CGPath {
    let p = CGMutablePath()
    func pt(_ px: CGFloat, _ py: CGFloat) -> CGPoint {
        CGPoint(x: x + (mirrored ? 40 - px : px) * u, y: y + py * u)
    }
    p.move(to: pt(36, 100))
    p.addCurve(to: pt(22, 86), control1: pt(26, 100), control2: pt(22, 96))
    p.addLine(to: pt(22, 62))
    p.addCurve(to: pt(6, 50), control1: pt(22, 54), control2: pt(14, 50))
    p.addCurve(to: pt(22, 38), control1: pt(14, 50), control2: pt(22, 46))
    p.addLine(to: pt(22, 14))
    p.addCurve(to: pt(36, 0), control1: pt(22, 4), control2: pt(26, 0))
    return p
}

func drawIcon(_ c: CGContext, _ s: CGFloat) {
    let k = s / 1024
    let tile = CGRect(x: 100 * k, y: 100 * k, width: 824 * k, height: 824 * k)
    let tilePath = CGPath(roundedRect: tile, cornerWidth: 185 * k, cornerHeight: 185 * k, transform: nil)

    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12 * k), blur: 28 * k, color: color(0, 0.4))
    c.addPath(tilePath); c.setFillColor(color(night)); c.fillPath()
    c.restoreGState()

    c.saveGState()
    c.addPath(tilePath); c.clip()
    c.drawLinearGradient(gradient([color(0x064A44), color(night), color(deep)]),
                         start: CGPoint(x: tile.minX, y: tile.maxY), end: CGPoint(x: tile.maxX, y: tile.minY), options: [])
    c.drawRadialGradient(gradient([color(0xFFFFFF, 0.16), color(0xFFFFFF, 0)]),
                         startCenter: CGPoint(x: tile.midX, y: tile.maxY), startRadius: 0,
                         endCenter: CGPoint(x: tile.midX, y: tile.maxY), endRadius: 600 * k, options: [])
    c.restoreGState()

    // Two braces, 440 pt tall, with the brand's off-register pink/teal ghosts, holding a glowing core.
    let u = 4.4 * k
    let top = tile.midY - 50 * u
    let left = bracePath(tile.midX - 290 * k, top, u, mirrored: false)
    let right = bracePath(tile.midX + 290 * k - 40 * u, top, u, mirrored: true)
    c.setLineCap(.round)
    c.setLineJoin(.round)
    for path in [left, right] {
        for (dx, col) in [(-9 * k, pink), (9 * k, teal)] {
            c.saveGState(); c.translateBy(x: dx, y: 0)
            c.addPath(path); c.setStrokeColor(color(col, 0.5)); c.setLineWidth(9 * u); c.strokePath()
            c.restoreGState()
        }
    }
    for (path, col) in [(left, pink), (right, teal)] {
        c.saveGState()
        c.setShadow(offset: .zero, blur: 30 * k, color: color(col, 0.8))
        c.addPath(path); c.setStrokeColor(color(ink)); c.setLineWidth(9 * u); c.strokePath()
        c.restoreGState()
    }
    // The "box": a warm rounded square between the braces.
    let core = CGRect(x: tile.midX - 62 * k, y: tile.midY - 62 * k, width: 124 * k, height: 124 * k)
    c.saveGState()
    c.setShadow(offset: .zero, blur: 60 * k, color: color(amber, 1))
    c.addPath(CGPath(roundedRect: core, cornerWidth: 30 * k, cornerHeight: 30 * k, transform: nil))
    c.setFillColor(color(amber)); c.fillPath()
    c.restoreGState()
}

func render(_ size: CGSize, to path: String, _ draw: (CGContext) -> Void) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    draw(ctx.cgContext)
    ctx.flushGraphics()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

let args = CommandLine.arguments
guard args.count >= 3, args[1] == "icon" else {
    print("usage: swift draw.swift icon <out.png>")
    exit(1)
}
render(CGSize(width: 1024, height: 1024), to: args[2]) { drawIcon($0, 1024) }
