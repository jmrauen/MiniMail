// Erzeugt Resources/AppIcon.icns für MiniMail.  Aufruf: swift Tools/make_icon.swift
import AppKit

func sparkle(_ c: CGPoint, _ r: CGFloat, inner: CGFloat = 0.18) -> CGPath {
    // Vierzackiger Funke mit nach innen gewölbten Kanten.
    let p = CGMutablePath()
    let k = r * inner
    p.move(to: CGPoint(x: c.x, y: c.y + r))
    p.addQuadCurve(to: CGPoint(x: c.x + r, y: c.y), control: CGPoint(x: c.x + k, y: c.y + k))
    p.addQuadCurve(to: CGPoint(x: c.x, y: c.y - r), control: CGPoint(x: c.x + k, y: c.y - k))
    p.addQuadCurve(to: CGPoint(x: c.x - r, y: c.y), control: CGPoint(x: c.x - k, y: c.y - k))
    p.addQuadCurve(to: CGPoint(x: c.x, y: c.y + r), control: CGPoint(x: c.x - k, y: c.y + k))
    p.closeSubpath()
    return p
}

func draw(_ size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.scaleBy(x: size / 1024, y: size / 1024)
    let cs = CGColorSpaceCreateDeviceRGB()

    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)

    // dezenter Schatten
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: NSColor.black.withAlphaComponent(0.28).cgColor)
    ctx.addPath(squircle); ctx.setFillColor(NSColor.black.cgColor); ctx.fillPath()
    ctx.restoreGState()

    // ruhiger Verlauf Indigo → Violett
    ctx.saveGState()
    ctx.addPath(squircle); ctx.clip()
    let bg = CGGradient(colorsSpace: cs, colors: [
        NSColor(srgbRed: 0.33, green: 0.31, blue: 0.96, alpha: 1).cgColor,
        NSColor(srgbRed: 0.46, green: 0.24, blue: 0.90, alpha: 1).cgColor,
    ] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    ctx.restoreGState()

    // Umschlag als Linie, mittig; die Spitze der Klappe ist der KI-Funke (Variante A).
    let env = CGRect(x: 232, y: 300, width: 560, height: 400)
    let tip = CGPoint(x: 512, y: 470)
    ctx.setStrokeColor(NSColor.white.cgColor)
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.setLineWidth(40); ctx.setLineJoin(.round); ctx.setLineCap(.round)
    ctx.addPath(CGPath(roundedRect: env, cornerWidth: 64, cornerHeight: 64, transform: nil))
    ctx.strokePath()
    ctx.move(to: CGPoint(x: env.minX + 56, y: env.maxY - 50)); ctx.addLine(to: CGPoint(x: tip.x - 64, y: tip.y + 46))
    ctx.move(to: CGPoint(x: env.maxX - 56, y: env.maxY - 50)); ctx.addLine(to: CGPoint(x: tip.x + 64, y: tip.y + 46))
    ctx.strokePath()
    ctx.addPath(sparkle(tip, 92)); ctx.fillPath()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath)
let iconset = root.appendingPathComponent("Resources/AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = CGFloat(base * scale)
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try! draw(px).representation(using: .png, properties: [:])!.write(to: iconset.appendingPathComponent(name))
    }
}
try! draw(1024).representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("Resources/AppIcon-1024.png"))
print("Iconset geschrieben: \(iconset.path)")
