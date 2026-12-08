import AppKit

let outDir = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(calibratedRed: r, green: g, blue: b, alpha: a)
}

/// Köşeden merkeze bakan ok: ucu `tip`te, gövdesi `dir` yönünden gelir.
func arrow(tip: NSPoint, dir: CGVector, length: CGFloat, width: CGFloat) -> NSBezierPath {
    let p = NSBezierPath()
    let tail = NSPoint(x: tip.x + dir.dx * length, y: tip.y + dir.dy * length)
    p.move(to: tail)
    p.line(to: tip)
    // ok başı: uçtan geriye iki kol
    let head = length * 0.42
    let nx = -dir.dy, ny = dir.dx
    p.move(to: NSPoint(x: tip.x + (dir.dx + nx) * head * 0.72, y: tip.y + (dir.dy + ny) * head * 0.72))
    p.line(to: tip)
    p.line(to: NSPoint(x: tip.x + (dir.dx - nx) * head * 0.72, y: tip.y + (dir.dy - ny) * head * 0.72))
    p.lineWidth = width
    p.lineCapStyle = .round
    p.lineJoinStyle = .round
    return p
}

func render(_ size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    // macOS simge ızgarası: 1024'te 824'lük kare, altta gölge payı
    let side = s * 0.805
    let rect = NSRect(x: (s - side) / 2, y: (s - side) / 2 + s * 0.012, width: side, height: side)
    let shape = NSBezierPath(roundedRect: rect, xRadius: side * 0.225, yRadius: side * 0.225)

    NSGraphicsContext.saveGraphicsState()
    let drop = NSShadow()
    drop.shadowColor = color(0, 0, 0, 0.32)
    drop.shadowBlurRadius = s * 0.022
    drop.shadowOffset = NSSize(width: 0, height: -s * 0.010)
    drop.set()
    color(0.1, 0.4, 0.5).setFill()
    shape.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGradient(colors: [color(0.22, 0.86, 0.72), color(0.09, 0.62, 0.70), color(0.10, 0.36, 0.62)],
               atLocations: [0, 0.5, 1], colorSpace: .deviceRGB)?.draw(in: shape, angle: -90)

    NSGraphicsContext.saveGraphicsState()
    shape.addClip()
    let glow = NSGradient(starting: color(1, 1, 1, 0.28), ending: color(1, 1, 1, 0))
    glow?.draw(fromCenter: NSPoint(x: s / 2, y: rect.maxY), radius: 0,
               toCenter: NSPoint(x: s / 2, y: rect.maxY), radius: side * 0.72, options: [])
    NSGraphicsContext.restoreGraphicsState()

    let edge = NSBezierPath(roundedRect: rect.insetBy(dx: s * 0.002, dy: s * 0.002), xRadius: side * 0.222, yRadius: side * 0.222)
    edge.lineWidth = max(s * 0.004, 0.5)
    color(1, 1, 1, 0.22).setStroke()
    edge.stroke()

    let center = NSPoint(x: s / 2, y: s / 2 + s * 0.012)
    let small = size <= 32

    // Ortada küçük bir belge/fotoğraf kartı
    let card = NSRect(x: center.x - side * 0.17, y: center.y - side * 0.21, width: side * 0.34, height: side * 0.42)
    NSGraphicsContext.saveGraphicsState()
    let lift = NSShadow()
    lift.shadowColor = color(0, 0.15, 0.25, 0.4)
    lift.shadowBlurRadius = s * 0.02
    lift.shadowOffset = NSSize(width: 0, height: -s * 0.008)
    lift.set()
    color(1, 1, 1).setFill()
    NSBezierPath(roundedRect: card, xRadius: side * 0.04, yRadius: side * 0.04).fill()
    NSGraphicsContext.restoreGraphicsState()

    if !small {
        // kartın içinde dağ ve güneş: fotoğraf
        let inner = card.insetBy(dx: side * 0.04, dy: side * 0.05)
        let sky = NSBezierPath(roundedRect: inner, xRadius: side * 0.015, yRadius: side * 0.015)
        NSGradient(starting: color(0.80, 0.95, 0.98), ending: color(0.62, 0.86, 0.95))?.draw(in: sky, angle: -90)
        NSGraphicsContext.saveGraphicsState()
        sky.addClip()
        color(1.0, 0.76, 0.25).setFill()
        let r = inner.width * 0.13
        NSBezierPath(ovalIn: NSRect(x: inner.maxX - r * 3, y: inner.maxY - r * 3, width: r * 2, height: r * 2)).fill()
        let hill = NSBezierPath()
        hill.move(to: NSPoint(x: inner.minX, y: inner.minY))
        hill.line(to: NSPoint(x: inner.minX, y: inner.minY + inner.height * 0.30))
        hill.line(to: NSPoint(x: inner.minX + inner.width * 0.38, y: inner.minY + inner.height * 0.62))
        hill.line(to: NSPoint(x: inner.minX + inner.width * 0.62, y: inner.minY + inner.height * 0.36))
        hill.line(to: NSPoint(x: inner.minX + inner.width * 0.78, y: inner.minY + inner.height * 0.48))
        hill.line(to: NSPoint(x: inner.maxX, y: inner.minY + inner.height * 0.30))
        hill.line(to: NSPoint(x: inner.maxX, y: inner.minY))
        hill.close()
        color(0.12, 0.58, 0.55).setFill()
        hill.fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    // Dört köşeden karta doğru oklar
    let w = s * (small ? 0.075 : 0.05)
    let d = side * 0.255
    let len = side * 0.15
    color(1, 1, 1).setStroke()
    for (sx, sy) in [(-1.0, 1.0), (1.0, 1.0), (-1.0, -1.0), (1.0, -1.0)] {
        let tip = NSPoint(x: center.x + CGFloat(sx) * d, y: center.y + CGFloat(sy) * d)
        let k = 1 / sqrt(2.0)
        arrow(tip: tip, dir: CGVector(dx: CGFloat(sx * k), dy: CGFloat(sy * k)), length: len, width: w).stroke()
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
                   ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try render(px).write(to: URL(fileURLWithPath: "\(outDir)/icon_\(name).png"))
}
