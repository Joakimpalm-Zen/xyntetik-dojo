// The app icon, drawn from the same numbers as the other Xyntetik marks (the Ensō in the brand gradient
// with three coral dots) with Bocka's glyph inside the ring: two steps of the outline and a brush tick as
// the third, in a blue between Swedish flag blue and Japanese indigo. On a sheet of recycled paper, like
// Dojo's. No image file is checked in; `make app` runs this. packaging/marks/ holds the same mark as SVG.
//
//   swift packaging/make-icon.swift build/AppIcon.iconset && iconutil -c icns build/AppIcon.iconset
import AppKit
import Foundation

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func rgb(_ v: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: a)
}

enum Enso {
    static let center = CGPoint(x: 50, y: 50)
    static let radius: CGFloat = 40
    /// From the upper left (245) down the left side, along the bottom and up to the upper right (300),
    /// the long way round: the angle decreases, as the SVG's sweep flag says.
    static let startDegrees: CGFloat = 245
    static let endDegrees: CGFloat = 300 - 360
    static let strokeWidth: CGFloat = 9
    static let dots: [(x: CGFloat, y: CGFloat, r: CGFloat, color: UInt32)] =
        [(70.5, 14.9, 5.4, 0xFF7A5C), (77.8, 9.2, 2.7, 0xFF9A80), (82.6, 4.8, 1.6, 0xFFBBA8)]
}

/// Draws one icon of `size` pixels. Coordinates are y down, like the SVG; the context is flipped once.
func draw(size: Int) -> CGImage {
    let s = CGFloat(size)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.translateBy(x: 0, y: s)
    ctx.scaleBy(x: 1, y: -1)

    // macOS icon shape: a rounded square with a margin, as the system's own icons have.
    let margin = s * 0.09
    let box = CGRect(x: margin, y: margin, width: s - 2 * margin, height: s - 2 * margin)
    let shape = CGPath(roundedRect: box, cornerWidth: box.width * 0.225, cornerHeight: box.height * 0.225, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.03, color: rgb(0x000000, 0.35))
    ctx.addPath(shape)
    ctx.setFillColor(rgb(0xECE7DB))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let paper = CGGradient(colorsSpace: space, colors: [rgb(0xF1EDE3), rgb(0xE3DED1)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(paper, start: CGPoint(x: box.minX, y: box.minY), end: CGPoint(x: box.maxX, y: box.maxY), options: [])
    // The fibre flecks of recycled paper, from a fixed seed so every size gets the same sheet.
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    func next() -> CGFloat {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return CGFloat(state >> 33) / CGFloat(1 << 31)
    }
    for _ in 0..<220 {
        let x = box.minX + next() * box.width, y = box.minY + next() * box.height
        let long = (0.8 + next() * 2.2) * s / 100, wide = (0.5 + next() * 0.6) * s / 100
        ctx.setFillColor(rgb(0x6B5E48, 0.06 + next() * 0.1))
        ctx.fillEllipse(in: CGRect(x: x, y: y, width: long, height: wide))
    }

    // The mark fills 62% of the box, centred.
    let markSize = box.width * 0.62
    let origin = CGPoint(x: box.midX - markSize / 2, y: box.midY - markSize / 2)
    let scale = markSize / 100
    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: origin.x + x * scale, y: origin.y + y * scale) }

    let arc = CGMutablePath()
    var degrees = Enso.startDegrees
    while degrees >= Enso.endDegrees {
        let a = degrees * .pi / 180
        let p = point(Enso.center.x + Enso.radius * cos(a), Enso.center.y + Enso.radius * sin(a))
        if degrees == Enso.startDegrees { arc.move(to: p) } else { arc.addLine(to: p) }
        degrees -= 1
    }
    let teal = CGGradient(colorsSpace: space, colors: [rgb(0x159A89), rgb(0x2FD0B9)] as CFArray, locations: [0, 1])!
    let gradientStart = CGPoint(x: origin.x + 10 * scale, y: origin.y)
    let gradientEnd = CGPoint(x: origin.x + 90 * scale, y: origin.y)

    ctx.saveGState()
    ctx.addPath(arc)
    ctx.setLineWidth(Enso.strokeWidth * scale)
    ctx.setLineCap(.round)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    ctx.drawLinearGradient(teal, start: gradientStart, end: gradientEnd, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()

    // Bocka's glyph: two steps of the staircase, fading in, and the tick as the third step.
    let blue: UInt32 = 0x14609F
    for (x, y, alpha) in [(24.0, 27.5, 0.45), (32.0, 40.5, 0.7)] as [(CGFloat, CGFloat, CGFloat)] {
        let o = point(x, y)
        let step = CGPath(roundedRect: CGRect(x: o.x, y: o.y, width: 24 * scale, height: 9.5 * scale),
                          cornerWidth: 2.5 * scale, cornerHeight: 2.5 * scale, transform: nil)
        ctx.addPath(step)
        ctx.setFillColor(rgb(blue, alpha))
        ctx.fillPath()
    }
    // A brush stroke: wider where the brush presses, thin where it lifts. Two round-ended tapers.
    func taper(_ from: (CGFloat, CGFloat, CGFloat), _ to: (CGFloat, CGFloat, CGFloat)) {
        let a = atan2(to.1 - from.1, to.0 - from.0)
        let path = CGMutablePath()
        let steps = 24
        for i in 0...steps {
            let t = a - .pi / 2 + .pi * CGFloat(i) / CGFloat(steps)
            let p = point(to.0 + to.2 / 2 * cos(t), to.1 + to.2 / 2 * sin(t))
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        for i in 0...steps {
            let t = a + .pi / 2 + .pi * CGFloat(i) / CGFloat(steps)
            path.addLine(to: point(from.0 + from.2 / 2 * cos(t), from.1 + from.2 / 2 * sin(t)))
        }
        path.closeSubpath()
        ctx.addPath(path)
        ctx.setFillColor(rgb(blue))
        ctx.fillPath()
    }
    taper((40.5, 57, 4.8), (49, 67.5, 7.4))
    taper((49, 67.5, 7.4), (70.5, 43, 2.4))

    for dot in Enso.dots {
        let c = point(dot.x, dot.y)
        ctx.setFillColor(rgb(dot.color))
        ctx.fillEllipse(in: CGRect(x: c.x - dot.r * scale, y: c.y - dot.r * scale, width: dot.r * 2 * scale, height: dot.r * 2 * scale))
    }
    ctx.restoreGState()
    return ctx.makeImage()!
}

func write(_ image: CGImage, _ name: String) throws {
    let rep = NSBitmapImageRep(cgImage: image)
    let data = rep.representation(using: .png, properties: [:])!
    try data.write(to: URL(fileURLWithPath: out).appendingPathComponent(name))
}

for base in [16, 32, 128, 256, 512] {
    try write(draw(size: base), "icon_\(base)x\(base).png")
    try write(draw(size: base * 2), "icon_\(base)x\(base)@2x.png")
}
print("wrote \(out)")
