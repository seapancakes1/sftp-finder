// Draws the background of Moor's disk image window: a sky, a sailboat on
// the water, and a dotted course from the app to Applications.
//
// Usage: swift scripts/dmg/background.swift OUTDIR [--preview APP]
//   Writes OUTDIR/background.png (1x) and OUTDIR/background@2x.png.
//   --preview also writes OUTDIR/preview-light.png and preview-dark.png,
//   with APP's icon, the Applications icon and both label colors drawn in,
//   to check the layout without opening Finder.
//
// The layout constants match scripts/dmg/settings.py. Finder draws the icon
// labels in black in light mode and in white in dark mode, so the band
// behind the labels is a mid blue that reads with either.

import AppKit

let width: CGFloat = 660
let height: CGFloat = 420
let appIconCenter = CGPoint(x: 180, y: 190)
let applicationsCenter = CGPoint(x: 480, y: 190)
let iconSize: CGFloat = 112

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

/// A sine wave across the window, closed along the bottom edge.
func wavePath(baseline: CGFloat, amplitude: CGFloat, wavelength: CGFloat, phase: CGFloat) -> CGPath {
    let path = CGMutablePath()
    path.move(to: CGPoint(x: 0, y: height))
    var x: CGFloat = 0
    while x <= width {
        let y = baseline + amplitude * sin(2 * .pi * x / wavelength + phase)
        path.addLine(to: CGPoint(x: x, y: y))
        x += 2
    }
    path.addLine(to: CGPoint(x: width, y: height))
    path.closeSubpath()
    return path
}

/// A short open wave stroke, like the ones under the boat in the app icon.
func waveStroke(from startX: CGFloat, to endX: CGFloat, baseline: CGFloat, amplitude: CGFloat, wavelength: CGFloat) -> CGPath {
    let path = CGMutablePath()
    var x = startX
    path.move(to: CGPoint(x: x, y: baseline))
    while x <= endX {
        path.addLine(to: CGPoint(x: x, y: baseline - amplitude * sin(2 * .pi * (x - startX) / wavelength)))
        x += 1
    }
    return path
}

func cloud(_ ctx: CGContext, at origin: CGPoint, scale: CGFloat, alpha: CGFloat) {
    ctx.saveGState()
    ctx.translateBy(x: origin.x, y: origin.y)
    ctx.scaleBy(x: scale, y: scale)
    ctx.setFillColor(color(0xFFFFFF, alpha))
    let puffs: [CGRect] = [
        CGRect(x: 0, y: 14, width: 34, height: 22),
        CGRect(x: 14, y: 2, width: 32, height: 30),
        CGRect(x: 36, y: 8, width: 30, height: 26),
        CGRect(x: 54, y: 16, width: 26, height: 20),
    ]
    let body = CGMutablePath()
    for puff in puffs { body.addEllipse(in: puff) }
    body.addRoundedRect(in: CGRect(x: 8, y: 22, width: 66, height: 14), cornerWidth: 7, cornerHeight: 7)
    ctx.addPath(body)
    ctx.fillPath()
    ctx.restoreGState()
}

func gull(_ ctx: CGContext, at p: CGPoint, span: CGFloat) {
    let path = CGMutablePath()
    path.move(to: CGPoint(x: p.x - span, y: p.y - span * 0.35))
    path.addQuadCurve(to: p, control: CGPoint(x: p.x - span * 0.45, y: p.y - span * 0.75))
    path.addQuadCurve(to: CGPoint(x: p.x + span, y: p.y - span * 0.35), control: CGPoint(x: p.x + span * 0.45, y: p.y - span * 0.75))
    ctx.addPath(path)
    ctx.setStrokeColor(color(0x173E8C, 0.55))
    ctx.setLineWidth(1.8)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()
}

/// The sailboat, drawn with its waterline at the origin (y grows downward).
func sailboat(_ ctx: CGContext) {
    ctx.setFillColor(color(0xFFFFFF))

    let hull = CGMutablePath()
    hull.move(to: CGPoint(x: -50, y: -20))
    hull.addLine(to: CGPoint(x: 44, y: -24))
    hull.addQuadCurve(to: CGPoint(x: 50, y: -18), control: CGPoint(x: 52, y: -25))
    hull.addQuadCurve(to: CGPoint(x: 30, y: 4), control: CGPoint(x: 44, y: -4))
    hull.addLine(to: CGPoint(x: -36, y: 4))
    hull.addQuadCurve(to: CGPoint(x: -50, y: -20), control: CGPoint(x: -46, y: -6))
    hull.closeSubpath()
    ctx.addPath(hull)
    ctx.fillPath()

    // Mast.
    ctx.setStrokeColor(color(0xFFFFFF))
    ctx.setLineWidth(4.5)
    ctx.setLineCap(.round)
    ctx.move(to: CGPoint(x: 1, y: -26))
    ctx.addLine(to: CGPoint(x: 6, y: -118))
    ctx.strokePath()

    // Mainsail, bellied out to the right of the mast.
    let main = CGMutablePath()
    main.move(to: CGPoint(x: 11, y: -114))
    main.addCurve(to: CGPoint(x: 52, y: -36), control1: CGPoint(x: 42, y: -98), control2: CGPoint(x: 62, y: -62))
    main.addQuadCurve(to: CGPoint(x: 42, y: -30), control: CGPoint(x: 50, y: -30))
    main.addLine(to: CGPoint(x: 8, y: -30))
    main.closeSubpath()
    ctx.addPath(main)
    ctx.fillPath()

    // Jib, ahead of the mast.
    let jib = CGMutablePath()
    jib.move(to: CGPoint(x: -1, y: -98))
    jib.addLine(to: CGPoint(x: -40, y: -36))
    jib.addQuadCurve(to: CGPoint(x: -36, y: -31), control: CGPoint(x: -42, y: -31))
    jib.addLine(to: CGPoint(x: -4, y: -31))
    jib.closeSubpath()
    ctx.addPath(jib)
    ctx.fillPath()

    // A little pennant at the masthead.
    let flag = CGMutablePath()
    flag.move(to: CGPoint(x: 6, y: -118))
    flag.addLine(to: CGPoint(x: -10, y: -113))
    flag.addLine(to: CGPoint(x: 5, y: -109))
    flag.closeSubpath()
    ctx.addPath(flag)
    ctx.setFillColor(color(0xFFD66B))
    ctx.fillPath()
}

func drawText(_ string: String, centeredAt center: CGPoint, size: CGFloat, weight: NSFont.Weight, color textColor: NSColor) {
    var font = NSFont.systemFont(ofSize: size, weight: weight)
    if let rounded = font.fontDescriptor.withDesign(.rounded), let roundedFont = NSFont(descriptor: rounded, size: size) {
        font = roundedFont
    }
    let attributed = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: textColor])
    let bounds = attributed.size()
    attributed.draw(at: CGPoint(x: center.x - bounds.width / 2, y: center.y - bounds.height / 2))
}

func drawBackground(_ ctx: CGContext) {
    // Sky: pale at the top, deepening to the mid blue behind the labels.
    let sky = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
        colors: [color(0xA7C6F8), color(0x7FA7F0), color(0x3A6BD0)] as CFArray,
        locations: [0, 0.35, 1]
    )
    if let sky {
        ctx.drawLinearGradient(sky, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: 300), options: [.drawsAfterEndLocation])
    }

    // Sun glow, top right.
    let glow = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
        colors: [color(0xFFF6D8, 0.9), color(0xFFF6D8, 0)] as CFArray,
        locations: [0, 1]
    )
    if let glow {
        ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 590, y: 44), startRadius: 0, endCenter: CGPoint(x: 590, y: 44), endRadius: 110, options: [])
    }
    ctx.setFillColor(color(0xFFF9E6))
    ctx.fillEllipse(in: CGRect(x: 572, y: 26, width: 36, height: 36))

    cloud(ctx, at: CGPoint(x: 38, y: 92), scale: 0.9, alpha: 0.85)
    cloud(ctx, at: CGPoint(x: 498, y: 96), scale: 0.62, alpha: 0.7)
    gull(ctx, at: CGPoint(x: 512, y: 70), span: 7)
    gull(ctx, at: CGPoint(x: 532, y: 80), span: 5)

    drawText("Drag Moor to Applications to set sail", centeredAt: CGPoint(x: width / 2, y: 44), size: 17, weight: .semibold, color: NSColor(cgColor: color(0x0E2A66)) ?? .black)

    // The course: a dotted arc from the app to Applications.
    let course = CGMutablePath()
    course.move(to: CGPoint(x: appIconCenter.x + 74, y: appIconCenter.y - 6))
    course.addQuadCurve(to: CGPoint(x: applicationsCenter.x - 80, y: applicationsCenter.y - 6), control: CGPoint(x: width / 2, y: appIconCenter.y - 56))
    ctx.addPath(course)
    ctx.setStrokeColor(color(0xFFFFFF, 0.95))
    ctx.setLineWidth(4)
    ctx.setLineCap(.round)
    ctx.setLineDash(phase: 0, lengths: [0.1, 10])
    ctx.strokePath()
    ctx.setLineDash(phase: 0, lengths: [])
    // Arrowhead, turned to follow the end of the arc.
    let end = CGPoint(x: applicationsCenter.x - 80, y: applicationsCenter.y - 6)
    let control = CGPoint(x: width / 2, y: appIconCenter.y - 56)
    let angle = atan2(end.y - control.y, end.x - control.x)
    ctx.saveGState()
    ctx.translateBy(x: end.x, y: end.y)
    ctx.rotate(by: angle)
    let head = CGMutablePath()
    head.move(to: CGPoint(x: -9, y: -9))
    head.addLine(to: CGPoint(x: 3, y: 0))
    head.addLine(to: CGPoint(x: -9, y: 9))
    ctx.addPath(head)
    ctx.setLineWidth(4)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()

    // Back swell, then the boat, then the nearer water over its hull.
    ctx.addPath(wavePath(baseline: 304, amplitude: 4, wavelength: 110, phase: 0.6))
    ctx.setFillColor(color(0x5F8FEC))
    ctx.fillPath()

    ctx.saveGState()
    ctx.translateBy(x: width / 2 + 4, y: 316)
    ctx.rotate(by: -0.06)
    ctx.scaleBy(x: 0.72, y: 0.72)
    sailboat(ctx)
    ctx.restoreGState()

    ctx.addPath(wavePath(baseline: 324, amplitude: 6, wavelength: 150, phase: 2.2))
    ctx.setFillColor(color(0x2D62D8))
    ctx.fillPath()

    ctx.saveGState()
    ctx.addPath(wavePath(baseline: 356, amplitude: 7, wavelength: 190, phase: 0.3))
    ctx.clip()
    let deep = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
        colors: [color(0x1D52C6), color(0x12399A)] as CFArray,
        locations: [0, 1]
    )
    if let deep {
        ctx.drawLinearGradient(deep, start: CGPoint(x: 0, y: 348), end: CGPoint(x: 0, y: height), options: [])
    }
    ctx.restoreGState()

    // White wave strokes, the same rounded waves as the icon.
    ctx.setStrokeColor(color(0xFFFFFF, 0.9))
    ctx.setLineWidth(4)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.addPath(waveStroke(from: 284, to: 384, baseline: 340, amplitude: 4.5, wavelength: 45))
    ctx.strokePath()
    ctx.setStrokeColor(color(0xFFFFFF, 0.55))
    ctx.setLineWidth(3)
    ctx.addPath(waveStroke(from: 70, to: 160, baseline: 384, amplitude: 3.5, wavelength: 45))
    ctx.strokePath()
    ctx.addPath(waveStroke(from: 486, to: 576, baseline: 392, amplitude: 3.5, wavelength: 45))
    ctx.strokePath()
}

func render(scale: CGFloat, extras: ((CGContext) -> Void)? = nil) -> NSBitmapImageRep? {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ), let graphics = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = graphics
    let ctx = graphics.cgContext
    // Top-left origin, y down, in points; flipped so AppKit text draws upright.
    ctx.translateBy(x: 0, y: height * scale)
    ctx.scaleBy(x: scale, y: -scale)
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
    drawBackground(ctx)
    extras?(ctx)
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func write(_ rep: NSBitmapImageRep?, to url: URL) throws {
    guard let data = rep?.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "background", code: 1, userInfo: [NSLocalizedDescriptionKey: "couldn't render \(url.lastPathComponent)"])
    }
    try data.write(to: url)
}

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    FileHandle.standardError.write("usage: background.swift OUTDIR [--preview APP]\n".data(using: .utf8) ?? Data())
    exit(2)
}
let outDir = URL(fileURLWithPath: arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
try write(render(scale: 1), to: outDir.appendingPathComponent("background.png"))
try write(render(scale: 2), to: outDir.appendingPathComponent("background@2x.png"))

if arguments.count >= 4, arguments[2] == "--preview" {
    let appIcon = NSWorkspace.shared.icon(forFile: arguments[3])
    let folderIcon = NSWorkspace.shared.icon(forFile: "/Applications")
    for (name, label) in [("light", NSColor.black), ("dark", NSColor.white)] {
        let rep = render(scale: 2) { _ in
            for (icon, center, title) in [(appIcon, appIconCenter, "Moor"), (folderIcon, applicationsCenter, "Applications")] {
                icon.draw(in: CGRect(x: center.x - iconSize / 2, y: center.y - iconSize / 2, width: iconSize, height: iconSize))
                drawText(title, centeredAt: CGPoint(x: center.x, y: center.y + iconSize / 2 + 12), size: 13, weight: .regular, color: label)
            }
        }
        try write(rep, to: outDir.appendingPathComponent("preview-\(name).png"))
    }
}
