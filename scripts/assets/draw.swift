// Draws BraceBox's artwork with Core Graphics.
//   swift draw.swift icon <out.png>            1024×1024 app icon master
//   swift draw.swift dmg  <out.png> <scale>    DMG window background (660×500 pt)
//   swift draw.swift og   <out.png>            social preview for bracebox.oknice.dev (1200×630)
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

func blend(_ a: UInt32, _ b: UInt32, _ t: CGFloat) -> UInt32 {
    func ch(_ v: UInt32, _ s: UInt32) -> CGFloat { CGFloat((v >> s) & 0xff) }
    func mix(_ s: UInt32) -> UInt32 { UInt32(ch(a, s) + (ch(b, s) - ch(a, s)) * t) << s }
    return mix(16) | mix(8) | mix(0)
}

// DMG window: light, on brand. Icons (100 pt) sit at x=170 and x=490, y=180 from the top; the
// read-me sits at x=330, y=390. Coordinates below are in points from the top-left, like Finder's.
func drawDMG(_ c: CGContext, scale k: CGFloat) {
    let w = 660 * k, h = 500 * k
    func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * k, y: h - y * k) }
    c.drawLinearGradient(gradient([color(0xFFF8FC), color(0xF3FBFA), color(0xFFFBF0)]),
                         start: CGPoint(x: 0, y: h), end: CGPoint(x: w, y: 0), options: [])

    // Halftone field rising from the bottom edge, pink on the left fading to teal.
    let spacing = 15 * k
    var row = 0
    var y: CGFloat = 0
    while y < h * 0.55 {
        var x = row % 2 == 0 ? 0 : spacing / 2
        while x < w + spacing {
            let fall = 1 - y / (h * 0.55)
            let wave = 0.5 + 0.5 * sin(Double(x / k) * 0.035 + Double(y / k) * 0.05)
            let r = spacing * 0.36 * fall * (0.45 + 0.55 * wave)
            if r > 0.5 * k {
                c.setFillColor(color(blend(pink, teal, min(1, max(0, x / w))), 0.07 + 0.12 * fall))
                c.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
            }
            x += spacing
        }
        y += spacing; row += 1
    }
    // Soft glow behind each icon.
    for (cx, hex) in [(170 as CGFloat, pink), (490, teal)] {
        let p = P(cx, 180)
        c.drawRadialGradient(gradient([color(hex, 0.16), color(hex, 0)]), startCenter: p, startRadius: 0,
                             endCenter: p, endRadius: 110 * k, options: [])
    }

    // From the app to Applications: a row of amber "boxes" along a little hop, growing as they
    // go (the icon's core, on its way), then a teal chevron.
    let from = P(244, 190), to = P(400, 186), ctrl = P(320, 150)
    func bez(_ t: CGFloat) -> CGPoint {
        let u = 1 - t
        return CGPoint(x: u * u * from.x + 2 * u * t * ctrl.x + t * t * to.x,
                       y: u * u * from.y + 2 * u * t * ctrl.y + t * t * to.y)
    }
    let steps = 7
    for i in 0..<steps {
        let f = CGFloat(i) / CGFloat(steps - 1)
        let p = bez(f * 0.92)
        let s = (5 + 3.5 * f) * k
        c.addPath(CGPath(roundedRect: CGRect(x: p.x - s, y: p.y - s, width: 2 * s, height: 2 * s),
                         cornerWidth: s * 0.5, cornerHeight: s * 0.5, transform: nil))
        c.setFillColor(color(blend(amber, 0xF29A00, f), 0.4 + 0.55 * f))
        c.fillPath()
    }
    let tip = P(430, 180)
    c.setLineCap(.round); c.setLineJoin(.round)
    c.setStrokeColor(color(0x0FA796)); c.setLineWidth(4.5 * k)
    c.move(to: CGPoint(x: tip.x - 11 * k, y: tip.y + 13 * k))
    c.addLine(to: tip)
    c.addLine(to: CGPoint(x: tip.x - 11 * k, y: tip.y - 13 * k))
    c.strokePath()

    func text(_ s: String, size: CGFloat, weight: NSFont.Weight, hex: UInt32, alpha: CGFloat, y: CGFloat) {
        let attr = NSAttributedString(string: s, attributes: [
            .font: NSFont.systemFont(ofSize: size * k, weight: weight),
            .foregroundColor: NSColor(cgColor: color(hex, alpha))!,
        ])
        let sz = attr.size()
        attr.draw(at: CGPoint(x: (w - sz.width) / 2, y: h - y * k - sz.height / 2))
    }
    // Title with the family's off-register pink/teal ghosts.
    for (dx, hex, a) in [(0 as CGFloat, pink, 0.5 as CGFloat), (2.4, teal, 0.5), (1.2, night, 0.92)] {
        c.saveGState(); c.translateBy(x: dx * k, y: 0)
        text("Install BraceBox", size: 24, weight: .bold, hex: hex, alpha: a, y: 52)
        c.restoreGState()
    }
    text("Drag the app onto the Applications folder", size: 13, weight: .regular, hex: night, alpha: 0.55, y: 84)

    // Step 2, as a chip: what to do once it's installed.
    let line = NSAttributedString(string: "Then open any text file with it. Big files. No big deal.", attributes: [
        .font: NSFont.systemFont(ofSize: 12 * k, weight: .medium),
        .foregroundColor: NSColor(cgColor: color(0x0B7F74))!,
    ])
    let ls = line.size()
    let chip = CGRect(x: (w - ls.width) / 2 - 14 * k, y: h - 292 * k - 13 * k, width: ls.width + 28 * k, height: 26 * k)
    c.addPath(CGPath(roundedRect: chip, cornerWidth: 13 * k, cornerHeight: 13 * k, transform: nil))
    c.setFillColor(color(teal, 0.1)); c.fillPath()
    c.addPath(CGPath(roundedRect: chip.insetBy(dx: 0.5 * k, dy: 0.5 * k), cornerWidth: 12.5 * k, cornerHeight: 12.5 * k, transform: nil))
    c.setStrokeColor(color(teal, 0.3)); c.setLineWidth(1 * k); c.strokePath()
    line.draw(at: CGPoint(x: (w - ls.width) / 2, y: chip.midY - ls.height / 2))

    // Divider above the "Blocked by macOS?" read-me.
    c.setStrokeColor(color(night, 0.10)); c.setLineWidth(1 * k)
    c.move(to: P(230, 330)); c.addLine(to: P(430, 330)); c.strokePath()
}

// Social preview (1200×630): the icon on a pink-to-teal halftone, with the tagline.
func drawOG(_ c: CGContext) {
    let w: CGFloat = 1200, h: CGFloat = 630
    c.drawLinearGradient(gradient([color(0x064A44), color(night), color(deep)]),
                         start: CGPoint(x: 0, y: h), end: CGPoint(x: w, y: 0), options: [])
    let spacing: CGFloat = 22
    var row = 0
    var y: CGFloat = 0
    while y < h + spacing {
        var x = row % 2 == 0 ? 0 : spacing / 2
        while x < w + spacing {
            let d = hypot(x - 300, y - 315) / 900
            let wave = 0.5 + 0.5 * sin(Double(d) * 40)
            let r = spacing * 0.3 * max(0, 1 - d) * (0.4 + 0.6 * wave)
            if r > 0.5 {
                c.setFillColor(color(blend(pink, teal, min(1, max(0, x / w))), 0.12 + 0.22 * (1 - d)))
                c.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
            }
            x += spacing
        }
        y += spacing; row += 1
    }
    c.saveGState(); c.translateBy(x: 60, y: 105); drawIcon(c, 420); c.restoreGState()
    func text(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight, _ hex: UInt32, _ a: CGFloat, _ x: CGFloat, _ y: CGFloat) {
        NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight),
                                                   .foregroundColor: NSColor(cgColor: color(hex, a))!]).draw(at: CGPoint(x: x, y: y))
    }
    text("Big files.", 84, .heavy, pink, 0.7, 527, 340); text("Big files.", 84, .heavy, teal, 0.7, 533, 340)
    text("Big files.", 84, .heavy, ink, 1, 530, 340)
    text("No big deal.", 84, .heavy, amber, 1, 530, 240)
    text("BraceBox · a fast, native Mac text editor", 26, .medium, ink, 0.7, 533, 180)
    text("Opens 140 MB in about two seconds. Really gets JSON.", 22, .regular, ink, 0.5, 533, 140)
}

func render(_ size: CGSize, to path: String, _ draw: (CGContext) -> Void) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx   // text is drawn with AppKit
    draw(ctx.cgContext)
    ctx.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

let args = CommandLine.arguments
switch args.count >= 3 ? args[1] : "" {
case "icon": render(CGSize(width: 1024, height: 1024), to: args[2]) { drawIcon($0, 1024) }
case "dmg":
    let k = CGFloat(Double(args.count > 3 ? args[3] : "1") ?? 1)
    render(CGSize(width: 660 * k, height: 500 * k), to: args[2]) { drawDMG($0, scale: k) }
case "og": render(CGSize(width: 1200, height: 630), to: args[2]) { drawOG($0) }
default: print("usage: swift draw.swift icon|dmg|og <out.png> [scale]"); exit(1)
}
