import AppKit
import SwiftUI

/// The standalone window keeps its paper palette. The embedded plan follows its host.
enum Theme {
    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            color(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
        }
    }

    static let bg = Headless.hosted ? adaptive(0xF0F4F4, 0x101719) : color(0xD8D2BA)
    static let surface = Headless.hosted ? adaptive(0xFFFFFF, 0x192326) : color(0xE1DBC5)
    static let paper = Headless.hosted ? adaptive(0xF6F9F9, 0x152023) : color(0xE8E3CD)
    static let ink = Headless.hosted ? adaptive(0x16272B, 0xE5F0F0) : color(0x16232A)
    static let muted = Headless.hosted ? adaptive(0x536873, 0xA1B5BD) : color(0x514D45)
    static let line = Headless.hosted ? adaptive(0xDCE4E6, 0x324247) : color(0xC5BEA5)
    /// The rule between panes: deeper and wider than a hairline.
    static let rule = Headless.hosted ? adaptive(0xCEDCDE, 0x41565B) : color(0xB3AB92)
    static let ruleWidth: CGFloat = 2
    static let corner: CGFloat = 6
    /// The fibre flecks in the paper, drawn over the ground by `Paper`.
    static let fleck = color(0x6B5E48)
    /// Teal and coral are fills: too light for text or a glyph on paper, which take the ink tones.
    static let teal = color(0x14A08F)
    static let tealInk = Headless.hosted ? adaptive(0x006E60, 0x51D5BA) : color(0x0B5E54)
    static let coral = color(0xFF7A5C)
    static let coralInk = Headless.hosted ? adaptive(0xA53419, 0xFFA081) : color(0x8C3A21)
    static let blue = Headless.hosted ? adaptive(0x324EC4, 0x99B0FF) : color(0x2A47BC)
    /// The Xyntetik green for the name in the title bar, dark enough to read as text.
    static let brand = Headless.hosted ? adaptive(0x006E60, 0x51D5BA) : color(0x0B5E54)
    /// The x of the wordmark. Large text, so its bar is 3:1, and a lighter teal keeps it apart from the ink.
    static let wordmarkX = Headless.hosted ? adaptive(0x007C69, 0x51D5BA) : color(0x0E7C6E)
    /// What controls fill with. A default button's label is white, which teal does not carry.
    static let controlTint = Headless.hosted ? color(0x007C69) : tealInk
    /// How much teal a selected row takes. Stronger and the text tones drop below 4.5:1 on it.
    static let selectedWash: CGFloat = 0.14

    /// The mark's own colours, the same in both appearances.
    static let markTealStart = color(0x159A89)
    static let markTealEnd = color(0x2FD0B9)
    static let markCoral = color(0xFF7A5C)
    static let markCoralLight = color(0xFF9A80)
    static let markCoralLighter = color(0xFFBBA8)
    /// Bocka's glyph inside the ring.
    static let markBlue = color(0x14609F)

    static func color(_ rgb: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255, alpha: alpha)
    }

    /// `top` at `alpha` over `base`, as one solid colour.
    static func over(_ base: NSColor, _ top: NSColor, alpha: CGFloat) -> NSColor {
        guard let base = base.usingColorSpace(.sRGB), let top = top.usingColorSpace(.sRGB) else { return base }
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { b * alpha + a * (1 - alpha) }
        return NSColor(srgbRed: mix(base.redComponent, top.redComponent), green: mix(base.greenComponent, top.greenComponent),
                       blue: mix(base.blueComponent, top.blueComponent), alpha: 1)
    }

    /// The WCAG contrast ratio of two solid colours.
    static func contrast(_ a: NSColor, _ b: NSColor) -> CGFloat {
        func luminance(_ color: NSColor) -> CGFloat {
            guard let c = color.usingColorSpace(.sRGB) else { return 0 }
            func channel(_ v: CGFloat) -> CGFloat { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * channel(c.redComponent) + 0.7152 * channel(c.greenComponent) + 0.0722 * channel(c.blueComponent)
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    // MARK: fonts

    /// The name in the title bar, and the title of what is open.
    static let title = Font.system(size: 14, weight: .semibold)
    static let body = Font.callout
    static let heading = Font.callout.bold()
    static let caption = Font.caption
    static let mono = Font.system(.callout, design: .monospaced)
    static let monoCaption = Font.system(.caption, design: .monospaced)

    // MARK: the window

    /// Paper is the same colour by night: the controls stay in their light form under dark mode. The
    /// window keeps its title for the Dock and the Window menu, and hides it in the bar.
    static func dress() {
        NSApp.appearance = NSAppearance(named: .aqua)
        for window in NSApp.windows where window.canBecomeMain || Headless.isRequested {
            window.backgroundColor = bg
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
        }
    }

    // MARK: the Ensō

    /// The favicon's arc: centre (50, 50), radius 40, from the upper left round the bottom to the upper
    /// right, in a 100 by 100 box. packaging/make-icon.swift draws the same numbers, and the two must
    /// agree: the ring, the dots, and the glyph in `Glyph` below.
    enum Enso {
        static let center = CGPoint(x: 50, y: 50)
        static let radius: CGFloat = 40
        static let startDegrees: CGFloat = 245
        static let endDegrees: CGFloat = 300
        static let strokeWidth: CGFloat = 9
        static let dots: [(x: CGFloat, y: CGFloat, r: CGFloat)] = [(70.5, 14.9, 5.4), (77.8, 9.2, 2.7), (82.6, 4.8, 1.6)]

        /// Bocka's glyph: two steps of the outline, fading in, and a brush tick as the third.
        enum Glyph {
            static let steps: [(x: CGFloat, y: CGFloat, alpha: CGFloat)] = [(24, 27.5, 0.45), (32, 40.5, 0.7)]
            static let stepSize = CGSize(width: 24, height: 9.5)
            static let stepCorner: CGFloat = 2.5
            /// The tick as two tapers, each from (x, y, width) to (x, y, width).
            static let tapers: [((CGFloat, CGFloat, CGFloat), (CGFloat, CGFloat, CGFloat))] =
                [((40.5, 57, 4.8), (49, 67.5, 7.4)), ((49, 67.5, 7.4), (70.5, 43, 2.4))]

            /// A brush stroke: wider where the brush presses, thin where it lifts.
            static func taper(_ from: (CGFloat, CGFloat, CGFloat), _ to: (CGFloat, CGFloat, CGFloat), in rect: CGRect) -> Path {
                let scale = min(rect.width, rect.height) / 100
                func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * scale, y: rect.minY + y * scale) }
                let a = atan2(to.1 - from.1, to.0 - from.0)
                var path = Path()
                for i in 0...24 {
                    let t = a - .pi / 2 + .pi * CGFloat(i) / 24
                    let p = pt(to.0 + to.2 / 2 * cos(t), to.1 + to.2 / 2 * sin(t))
                    if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
                for i in 0...24 {
                    let t = a + .pi / 2 + .pi * CGFloat(i) / 24
                    path.addLine(to: pt(from.0 + from.2 / 2 * cos(t), from.1 + from.2 / 2 * sin(t)))
                }
                path.closeSubpath()
                return path
            }
        }

        /// Points along the arc, one per degree, y down as in the SVG: the long way round, leaving the
        /// break at the top.
        static var points: [CGPoint] {
            var degrees = startDegrees
            var out: [CGPoint] = []
            while degrees >= endDegrees - 360 {
                let a = degrees * .pi / 180
                out.append(CGPoint(x: center.x + radius * cos(a), y: center.y + radius * sin(a)))
                degrees -= 1
            }
            return out
        }

        static func path(in rect: CGRect) -> Path {
            let scale = min(rect.width, rect.height) / 100
            var p = Path()
            for (i, pt) in points.enumerated() {
                let q = CGPoint(x: rect.minX + pt.x * scale, y: rect.minY + pt.y * scale)
                if i == 0 { p.move(to: q) } else { p.addLine(to: q) }
            }
            return p
        }
    }
}

/// The Bocka mark: the Ensō with the brand gradient and the three coral dots, and the glyph inside it.
struct BockaMark: View {
    var body: some View {
        GeometryReader { geo in
            let rect = CGRect(origin: .zero, size: geo.size)
            let scale = min(rect.width, rect.height) / 100
            ZStack {
                Theme.Enso.path(in: rect)
                    .stroke(LinearGradient(colors: [Color(Theme.markTealStart), Color(Theme.markTealEnd)],
                                           startPoint: .leading, endPoint: .trailing),
                            style: StrokeStyle(lineWidth: Theme.Enso.strokeWidth * scale, lineCap: .round))
                ForEach(Array(Theme.Enso.Glyph.steps.enumerated()), id: \.offset) { _, step in
                    RoundedRectangle(cornerRadius: Theme.Enso.Glyph.stepCorner * scale)
                        .fill(Color(Theme.markBlue).opacity(step.alpha))
                        .frame(width: Theme.Enso.Glyph.stepSize.width * scale, height: Theme.Enso.Glyph.stepSize.height * scale)
                        .position(x: (step.x + Theme.Enso.Glyph.stepSize.width / 2) * scale,
                                  y: (step.y + Theme.Enso.Glyph.stepSize.height / 2) * scale)
                }
                ForEach(Array(Theme.Enso.Glyph.tapers.enumerated()), id: \.offset) { _, taper in
                    Theme.Enso.Glyph.taper(taper.0, taper.1, in: rect).fill(Color(Theme.markBlue))
                }
                ForEach(Array(Theme.Enso.dots.enumerated()), id: \.offset) { i, dot in
                    Circle()
                        .fill(Color([Theme.markCoral, Theme.markCoralLight, Theme.markCoralLighter][i]))
                        .frame(width: dot.r * 2 * scale, height: dot.r * 2 * scale)
                        .position(x: dot.x * scale, y: dot.y * scale)
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// The wordmark as the site sets it: "xyntetik" with a teal x.
// MARK: buttons

/// The one button look: flat, no bezel and no
/// shadow, at three levels. `primary` is filled teal, for the main action or the recommended answer;
/// `quiet` is paper with a hairline, for everything beside it; `textLink` is the label alone, for the
/// way out (Problem, Discuss). Dojo's Theme.swift states the same values under the same names.
enum FlatLook {
    static let corner: CGFloat = 7
    static let font = Font.system(size: 12)
    static let primaryWeight = Font.Weight.medium
    static let paddingH: CGFloat = 10
    static let paddingV: CGFloat = 3
    /// The label on teal.
    static let onTeal = Theme.color(0xFFFFFF)
    static let pressedOpacity = 0.75
    static let disabledOpacity = 0.45
    /// Under the pointer: a filled button lightens by this much white, a quiet one's hairline darkens to
    /// the rule, a link is underlined.
    static let hoverLift = 0.10
}

struct FlatButton: ButtonStyle {
    enum Level { case primary, quiet, textLink }
    let level: Level

    func makeBody(configuration: Configuration) -> some View {
        FlatButtonBody(level: level, label: configuration.label, pressed: configuration.isPressed)
    }
}

/// A flat button as drawn, with the pointer's state: a style alone cannot hold one.
private struct FlatButtonBody<Label: View>: View {
    let level: FlatButton.Level
    let label: Label
    let pressed: Bool
    @Environment(\.isEnabled) private var isEnabled
    @StateObject private var pointer = HoverBox()

    var body: some View {
        let alpha = (pressed ? FlatLook.pressedOpacity : 1) * (isEnabled ? 1 : FlatLook.disabledOpacity)
        let over = pointer.isOver && isEnabled
        let shape = RoundedRectangle(cornerRadius: FlatLook.corner)
        Group {
            switch level {
            case .primary:
                label
                    .font(FlatLook.font.weight(FlatLook.primaryWeight))
                    .foregroundStyle(Color(FlatLook.onTeal))
                    .padding(.horizontal, FlatLook.paddingH).padding(.vertical, FlatLook.paddingV)
                    .background(Color(Theme.controlTint), in: shape)
                    .overlay(shape.fill(Color.white.opacity(over ? FlatLook.hoverLift : 0)))
                    .contentShape(shape)
            case .quiet:
                label
                    .font(FlatLook.font)
                    .foregroundStyle(Color(Theme.ink))
                    .padding(.horizontal, FlatLook.paddingH).padding(.vertical, FlatLook.paddingV)
                    .background(Color(Theme.paper), in: shape)
                    .overlay(shape.strokeBorder(Color(over ? Theme.rule : Theme.line), lineWidth: 1))
                    .contentShape(shape)
            case .textLink:
                label
                    .font(FlatLook.font)
                    .foregroundStyle(Color(Theme.tealInk))
                    .underline(over)
                    .padding(.vertical, FlatLook.paddingV)
                    .contentShape(Rectangle())
            }
        }
        .opacity(alpha)
        .onHover { pointer.isOver = $0 }
    }
}

extension ButtonStyle where Self == FlatButton {
    static var primary: FlatButton { FlatButton(level: .primary) }
    static var quiet: FlatButton { FlatButton(level: .quiet) }
    static var textLink: FlatButton { FlatButton(level: .textLink) }
}

struct Wordmark: View {
    var size: CGFloat = 22

    var body: some View {
        HStack(spacing: 0) {
            Text("x").foregroundStyle(Color(Theme.wordmarkX))
            Text("yntetik").foregroundStyle(Color(Theme.ink))
        }
        .font(.system(size: size, weight: .semibold, design: .default))
        .tracking(-0.03 * size)
    }
}

/// A sheet of recycled paper: a tone with faint fibre flecks scattered over it. The flecks come from a
/// fixed seed, so the sheet looks the same every time it is drawn.
struct Paper: View {
    var tone: NSColor = Theme.bg
    var density: CGFloat = 1

    var body: some View {
        Color(tone).overlay(
            Canvas { context, size in
                var state: UInt64 = 0x9E37_79B9_7F4A_7C15
                func next() -> CGFloat {
                    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    return CGFloat(state >> 33) / CGFloat(1 << 31)
                }
                guard !Headless.hosted else { return }
                let count = Int(size.width * size.height / 900 * density)
                for _ in 0..<count {
                    let x = next() * size.width, y = next() * size.height
                    let long = 0.8 + next() * 2.2, wide = 0.5 + next() * 0.6
                    let alpha = 0.05 + next() * 0.09
                    let fleck = Path(ellipseIn: CGRect(x: x, y: y, width: long, height: wide))
                    context.fill(fleck, with: .color(Color(Theme.fleck).opacity(alpha)))
                }
            }
            .allowsHitTesting(false)
        )
    }
}

/// What a badge means, and so its colours. The ground is a wash of the tone, on paper whatever row it
/// sits on, so the text reads the same on a selected row; the text stays dark enough to read on it,
/// which coral alone is not.
enum BadgeTone {
    case claim, held, blocked, owner, neutral

    var text: NSColor {
        switch self {
        case .claim: return Theme.tealInk
        case .held: return Theme.ink
        case .blocked: return Theme.coralInk
        case .owner: return Theme.blue
        case .neutral: return Theme.muted
        }
    }

    /// The wash, and how much of it lies over the paper.
    var wash: (tone: NSColor, alpha: CGFloat) {
        switch self {
        case .claim: return (Theme.teal, 0.16)
        case .held: return (Theme.coral, 0.4)
        case .blocked: return (Theme.coralInk, 0.12)
        case .owner: return (Theme.blue, 0.14)
        case .neutral: return (Theme.line, 1)
        }
    }

    var ground: Color { Color(Theme.over(Theme.paper, wash.tone, alpha: wash.alpha)) }
}

/// A pane with nothing to show.
struct EmptyPane: View {
    let text: String

    var body: some View {
        VStack(spacing: 10) {
            BockaMark().frame(width: 40, height: 40).opacity(0.6)
            Text(text).font(Theme.body).foregroundStyle(Color(Theme.muted))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
