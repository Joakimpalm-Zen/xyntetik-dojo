import AppKit
import SwiftUI

/// The chrome follows the effective AppKit appearance. A terminal also needs concrete RGB
/// colours for its ANSI palette and its user-message band.
enum Theme {
    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            color(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
        }
    }

    static let bg = adaptive(0xF0F4F4, 0x101719)
    static let surface = adaptive(0xFFFFFF, 0x192326)
    static let paper = adaptive(0xF6F9F9, 0x152023)
    static let ink = adaptive(0x16272B, 0xE5F0F0)
    static let muted = adaptive(0x536873, 0xA1B5BD)
    static let line = adaptive(0xDCE4E6, 0x324247)
    static let rule = adaptive(0xCEDCDE, 0x41565B)
    static let tealInk = adaptive(0x006E60, 0x51D5BA)
    static let coralInk = adaptive(0xA53419, 0xFFA081)
    static let blue = adaptive(0x324EC4, 0x99B0FF)
    static let wordmarkX = adaptive(0x007C69, 0x51D5BA)
    static let stateIdle = adaptive(0x007C69, 0x51D5BA)
    static let stateRunning = adaptive(0x4F6BD8, 0x8BA0FF)
    static let stateExited = adaptive(0xC8532F, 0xFFA081)
    static let brand = adaptive(0x006E60, 0x51D5BA)

    static let teal = color(0x14A08F)
    static let coral = color(0xFF7A5C)
    static let action = color(0x007C69)
    static let ruleWidth: CGFloat = 1
    static let corner: CGFloat = 8
    static let paneCorner: CGFloat = 12
    static let paneGap: CGFloat = 10
    static let terminalInset = NSEdgeInsets(top: 6, left: 9, bottom: 7, right: 9)
    static let minimumContrast: CGFloat = 4.5
    static let terminalPaperDimmed = paper

    struct TerminalPalette {
        let dark: Bool
        var ink: NSColor { color(dark ? 0xE5F0F0 : 0x16272B) }
        func ground(dimmed: Bool) -> NSColor {
            color(dark ? (dimmed ? 0x152023 : 0x192326) : (dimmed ? 0xF6F9F9 : 0xFFFFFF))
        }
        func band(dimmed: Bool) -> (red: Int, green: Int, blue: Int) {
            if dark { return dimmed ? (0x19, 0x33, 0x32) : (0x1D, 0x3B, 0x39) }
            return dimmed ? (0xDB, 0xEE, 0xEB) : (0xE2, 0xF3, 0xF0)
        }
        var ansi: [UInt32] {
            if dark {
                return [0x101719, 0xFF918B, 0x51D5BA, 0xF1C86E, 0x96AEFF, 0xD9A5F8, 0x6CDAE5, 0xDBE6E8,
                        0x869BA4, 0xFFADA0, 0x74E7CA, 0xFFDA87, 0xADBEFF, 0xE9BAFF, 0x94E8EF, 0xFFFFFF]
            }
            return [0x16272B, 0xAE2D23, 0x066B52, 0x866100, 0x314EC2, 0x803A98, 0x006E60, 0xBFCBCD,
                    0x536873, 0xC43C2B, 0x06745D, 0x866500, 0x395AD0, 0x9146AA, 0x007666, 0xFFFFFF]
        }
    }

    /// The mark's own colours, the same in both appearances.
    static let markTealStart = color(0x159A89)
    static let markTealEnd = color(0x2FD0B9)
    static let markCoral = color(0xFF7A5C)
    static let markCoralLight = color(0xFF9A80)
    static let markCoralLighter = color(0xFFBBA8)

    static func color(_ rgb: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255, alpha: alpha)
    }


    // MARK: the Ensō

    /// The favicon's arc: centre (50, 50), radius 40, from the upper left round the bottom to the upper right,
    /// in a 100 by 100 box. `Icon` in packaging/make-icon.swift draws the same numbers.
    enum Enso {
        static let center = CGPoint(x: 50, y: 50)
        static let radius: CGFloat = 40
        static let startDegrees: CGFloat = 245
        static let endDegrees: CGFloat = 300
        static let strokeWidth: CGFloat = 9
        static let dots: [(x: CGFloat, y: CGFloat, r: CGFloat)] = [(70.5, 14.9, 5.4), (77.8, 9.2, 2.7), (82.6, 4.8, 1.6)]

        /// The torii inside the ring, in vermilion: two pillars, the curved top beam (kasagi) with its
        /// upturned ends, and the tie beam (nuki) through the pillars. Same box, y down.
        enum Torii {
            static let color = 0xD8432B
            static let pillarX: (CGFloat, CGFloat) = (39, 61)
            static let pillarTop: CGFloat = 36
            static let pillarBottom: CGFloat = 70
            static let pillarWidth: CGFloat = 4.5
            static let kasagiY: CGFloat = 33
            static let kasagiHalf: CGFloat = 21
            static let kasagiWidth: CGFloat = 4.5
            static let kasagiLift: CGFloat = 3
            static let nukiY: CGFloat = 44
            static let nukiHalf: CGFloat = 16
            static let nukiWidth: CGFloat = 3.5

            /// The strokes, each as (path, width), in `rect` (y down).
            static func strokes(in rect: CGRect) -> [(Path, CGFloat)] {
                let scale = min(rect.width, rect.height) / 100
                func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * scale, y: rect.minY + y * scale) }
                var kasagi = Path()
                kasagi.move(to: pt(50 - kasagiHalf, kasagiY - kasagiLift))
                kasagi.addQuadCurve(to: pt(50 + kasagiHalf, kasagiY - kasagiLift), control: pt(50, kasagiY + kasagiLift))
                var nuki = Path()
                nuki.move(to: pt(50 - nukiHalf, nukiY))
                nuki.addLine(to: pt(50 + nukiHalf, nukiY))
                var pillars = Path()
                for x in [pillarX.0, pillarX.1] {
                    pillars.move(to: pt(x, pillarTop))
                    pillars.addLine(to: pt(x, pillarBottom))
                }
                return [(kasagi, kasagiWidth * scale), (nuki, nukiWidth * scale), (pillars, pillarWidth * scale)]
            }
        }

        /// Points along the arc, one per degree, y down as in the SVG. From the upper left down the left
        /// side, along the bottom and up to the upper right: the long way round, with the angle decreasing
        /// (the SVG's sweep flag), leaving the break at the top.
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

        /// The arc as a SwiftUI path in `rect` (y down).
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

/// The Dojo mark: the Ensō with the brand gradient and the three coral dots, and the torii inside it.
struct EnsoMark: View {
    var body: some View {
        GeometryReader { geo in
            let rect = CGRect(origin: .zero, size: geo.size)
            let scale = min(rect.width, rect.height) / 100
            ZStack {
                Theme.Enso.path(in: rect)
                    .stroke(LinearGradient(colors: [Color(Theme.markTealStart), Color(Theme.markTealEnd)],
                                           startPoint: .leading, endPoint: .trailing),
                            style: StrokeStyle(lineWidth: Theme.Enso.strokeWidth * scale, lineCap: .round))
                ForEach(Array(Theme.Enso.Torii.strokes(in: rect).enumerated()), id: \.offset) { _, stroke in
                    stroke.0.stroke(Color(Theme.color(UInt32(Theme.Enso.Torii.color))),
                                    style: StrokeStyle(lineWidth: stroke.1, lineCap: .butt))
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

/// The Runner mark: the Ensō with the brand gradient, three amber speed lines fading in from the left and the
/// one coral dot, as Runner's own marks draw it. The same 100 by 100 box, y down, as `EnsoMark`.
struct RunnerMark: View {
    /// Each line: its left end, its right end, the top and bottom y at each end, as the mark's file has them.
    static let lines: [(left: CGFloat, right: CGFloat, leftTop: CGFloat, leftBottom: CGFloat, rightTop: CGFloat, rightBottom: CGFloat)] = [
        (27, 63, 38, 39, 35.9, 41.1), (21, 72, 49.5, 50.5, 46.7, 53.3), (29, 59, 61, 62, 58.9, 64.1),
    ]
    static let amber = Theme.color(0xFFA23A)

    var body: some View {
        GeometryReader { geo in
            let rect = CGRect(origin: .zero, size: geo.size)
            let scale = min(rect.width, rect.height) / 100
            ZStack {
                Theme.Enso.path(in: rect)
                    .stroke(LinearGradient(colors: [Color(Theme.markTealStart), Color(Theme.markTealEnd)],
                                           startPoint: .leading, endPoint: .trailing),
                            style: StrokeStyle(lineWidth: Theme.Enso.strokeWidth * scale, lineCap: .round))
                ForEach(Array(Self.lines.enumerated()), id: \.offset) { _, line in
                    let radius = (line.rightBottom - line.rightTop) / 2
                    Path { p in
                        p.move(to: CGPoint(x: line.left * scale, y: line.leftTop * scale))
                        p.addLine(to: CGPoint(x: line.right * scale, y: line.rightTop * scale))
                        p.addArc(center: CGPoint(x: line.right * scale, y: (line.rightTop + radius) * scale), radius: radius * scale,
                                 startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
                        p.addLine(to: CGPoint(x: line.left * scale, y: line.leftBottom * scale))
                        p.closeSubpath()
                    }
                    .fill(LinearGradient(stops: [.init(color: Color(Self.amber).opacity(0), location: 0),
                                                 .init(color: Color(Self.amber).opacity(0.9), location: 0.6),
                                                 .init(color: Color(Self.amber), location: 1)],
                                         startPoint: UnitPoint(x: line.left / 100, y: 0), endPoint: UnitPoint(x: line.right / 100, y: 0)))
                }
                let dot = Theme.Enso.dots[0]
                Circle()
                    .fill(Color(Theme.markCoral))
                    .frame(width: dot.r * 2 * scale, height: dot.r * 2 * scale)
                    .position(x: dot.x * scale, y: dot.y * scale)
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// The wordmark: "xyntetik" with a green x.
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

// MARK: buttons

/// The one button look, the owner's pick of 2026-11-10 (Bocka B6 variant 5, built in Bocka B8, here in D24):
/// flat, no bezel and no shadow, at three levels. `primary` is filled teal, for the main action; `quiet` is
/// paper with a hairline, for everything beside it; `textLink` is the label alone, for the lesser actions.
/// Bocka's Theme.swift states the same values under the same names.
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

/// Whether the pointer is over a button. An object, not @State: this SDK's @State needs Xcode's plugin.
final class ButtonHover: ObservableObject {
    @Published var on = false
}

struct FlatButton: ButtonStyle {
    enum Level { case primary, quiet, textLink }
    let level: Level

    func makeBody(configuration: Configuration) -> some View {
        FlatButtonBody(level: level, label: configuration.label, pressed: configuration.isPressed)
    }
}

private struct FlatButtonBody<Label: View>: View {
    let level: FlatButton.Level
    let label: Label
    let pressed: Bool
    @Environment(\.isEnabled) private var isEnabled
    @StateObject private var hover = ButtonHover()

    var body: some View {
        let alpha = (pressed ? FlatLook.pressedOpacity : 1) * (isEnabled ? 1 : FlatLook.disabledOpacity)
        let over = hover.on && isEnabled
        let shape = RoundedRectangle(cornerRadius: FlatLook.corner)
        Group {
            switch level {
            case .primary:
                label
                    .font(FlatLook.font.weight(FlatLook.primaryWeight))
                    .foregroundStyle(Color(FlatLook.onTeal))
                    .padding(.horizontal, FlatLook.paddingH).padding(.vertical, FlatLook.paddingV)
                    .background(Color(Theme.action), in: shape)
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
        .onHover { hover.on = $0 }
    }
}

extension ButtonStyle where Self == FlatButton {
    static var primary: FlatButton { FlatButton(level: .primary) }
    static var quiet: FlatButton { FlatButton(level: .quiet) }
    static var textLink: FlatButton { FlatButton(level: .textLink) }
}

/// A choice of a few, as flat segments: the chosen one on a teal wash with a teal hairline, the others quiet.
/// In place of the stock segmented control, so it sits beside the flat buttons without a bezel.
struct FlatSegments<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 6) {
            ForEach(options, id: \.value) { option in
                let chosen = option.value == selection
                Button(option.title) { selection = option.value }
                    .buttonStyle(FlatSegment(chosen: chosen))
                    .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
    }
}

private struct FlatSegment: ButtonStyle {
    let chosen: Bool

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: FlatLook.corner)
        configuration.label
            .font(FlatLook.font.weight(chosen ? FlatLook.primaryWeight : .regular))
            .foregroundStyle(Color(chosen ? Theme.tealInk : Theme.ink))
            .padding(.horizontal, FlatLook.paddingH + 4).padding(.vertical, FlatLook.paddingV + 1)
            .background(chosen ? Color(Theme.teal).opacity(0.16) : Color(Theme.paper), in: shape)
            .overlay(shape.strokeBorder(Color(chosen ? Theme.tealInk : Theme.line), lineWidth: 1))
            .contentShape(shape)
            .opacity(configuration.isPressed ? FlatLook.pressedOpacity : 1)
    }
}
