import AppKit
import SwiftUI

/// Lightweight snapshot of one task rendered directly in handwritten ink on the
/// quiet desktop margin — zero cards, zero container boxes, zero clickable chrome.
public struct MarginTaskSketch: Identifiable, Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case active
        case urgent
        case queued
        case done
        case cancelled
    }

    public let id: Int
    public let title: String
    public let kind: Kind
    public let note: String?

    public init(id: Int, title: String, kind: Kind, note: String? = nil) {
        self.id = id
        self.title = title
        self.kind = kind
        self.note = note
    }
}

/// Resolves macOS native Chinese/English handwritten ink fonts once (zero per-frame lookup).
public enum SketchFont {
    private static let regularName: String? = {
        for n in ["HanziPenSC-W3", "BradleyHandITCTT-Bold"] where NSFont(name: n, size: 16) != nil { return n }
        return nil
    }()
    private static let boldName: String? = {
        for n in ["HanziPenSC-W5", "HanziPenSC-W3", "BradleyHandITCTT-Bold"] where NSFont(name: n, size: 16) != nil { return n }
        return nil
    }()

    public static func hand(size: CGFloat, bold: Bool = false) -> Font {
        if let name = bold ? boldName : regularName {
            return .custom(name, size: size)
        }
        return .system(size: size, weight: bold ? .medium : .regular, design: .rounded)
    }
}

/// Official Vivic brand cloud silhouette (converted directly from official `vivic.edsionc.top.svg`,
/// viewBox 36 58 184 146) so the top presence & menu marks match Vivic's exact brand identity.
public struct VivicCloudShape: Shape {
    public init() {}
    public func path(in rect: CGRect) -> Path {
        // Normalize official SVG coordinates (x in 36..220, y in 58..204 -> width 184, height 146)
        let sx = rect.width / 184.0
        let sy = rect.height / 146.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + (x - 36.0) * sx, y: rect.minY + (y - 58.0) * sy)
        }
        // Smooth four-lobe organic Vivic cloud matching official SVG arcs cleanly at all scales
        var p = Path()
        p.move(to: pt(81, 192))
        p.addLine(to: pt(175, 192))
        // Right lobe
        p.addCurve(to: pt(208, 160), control1: pt(194, 192), control2: pt(208, 178))
        p.addCurve(to: pt(196, 133), control1: pt(208, 148), control2: pt(203, 139))
        // Upper main crown dome
        p.addCurve(to: pt(154, 72), control1: pt(200, 102), control2: pt(182, 72))
        p.addCurve(to: pt(111, 89), control1: pt(134, 72), control2: pt(119, 79))
        // Left shoulder lobe
        p.addCurve(to: pt(64, 131), control1: pt(82, 85), control2: pt(62, 106))
        // Lower-left rounded base
        p.addCurve(to: pt(48, 161), control1: pt(53, 137), control2: pt(48, 148))
        p.addCurve(to: pt(81, 192), control1: pt(48, 179), control2: pt(62, 192))
        p.closeSubpath()
        return p
    }
}

/// Official Vivic pearlescent 4-stop brand gradient + inner bloom + silk sheen (shared by Cloud & Cursor).
public enum VivicBrandStyle {
    public static let mint = Color(hex: 0x12D8CF)
    public static let sky = Color(hex: 0x4FB6F4)
    public static let orchid = Color(hex: 0xE58CFB)
    public static let violet = Color(hex: 0x8B68D4)
    public static let eyeInk = Color(hex: 0x231F3D)
    public static let pearlBloom = Color(hex: 0xFFE6FF)

    public static var primaryGradient: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: mint, location: 0.0),
                .init(color: sky, location: 0.32),
                .init(color: orchid, location: 0.60),
                .init(color: violet, location: 1.0),
            ],
            startPoint: UnitPoint(x: 0.1, y: 0.9),
            endPoint: UnitPoint(x: 0.9, y: 0.1)
        )
    }

    public static var innerBloom: RadialGradient {
        RadialGradient(
            colors: [pearlBloom.opacity(0.45), pearlBloom.opacity(0.0)],
            center: UnitPoint(x: 0.45, y: 0.35),
            startRadius: 0,
            endRadius: 20
        )
    }

    public static var silkSheen: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: Color.white.opacity(0.0), location: 0.30),
                .init(color: Color.white.opacity(0.42), location: 0.46),
                .init(color: Color.white.opacity(0.0), location: 0.62),
            ],
            startPoint: UnitPoint(x: 0.15, y: 0.25),
            endPoint: UnitPoint(x: 0.75, y: 0.85)
        )
    }
}

/// THE ONLY TOP-OF-SCREEN PRESENCE: Our official expressive Vivic Cloud centered beneath the menu bar.
/// Hidden when idle; expresses listening, thinking, acting, speaking, waiting and error solely through
/// its own eyes and delicate motion — zero text bars, zero pills, zero buttons.
public struct PresenceDotView: View {
    public let phase: AuraPhase
    public let micLevel: Double
    public let speakerLevel: Double
    public let time: Double
    public let active: Bool
    public let showStop: Bool

    @Environment(\.colorScheme) private var scheme

    public init(phase: AuraPhase, micLevel: Double, speakerLevel: Double, time: Double, active: Bool, showStop: Bool = false) {
        self.phase = phase
        self.micLevel = micLevel
        self.speakerLevel = speakerLevel
        self.time = time
        self.active = active
        self.showStop = showStop
    }

    public var body: some View {
        let isIdle = phase == .idle && !active
        let reduce = Theme.Motion.reduce
        let audio = phase == .listening ? micLevel : (phase == .speaking ? speakerLevel : 0)
        let bob: CGFloat = reduce ? 0 : CGFloat(sin(time * (phase == .speaking ? 4.8 : 2.2)) * (phase == .speaking ? 1.5 : 0.9))
        let scale: CGFloat = 1.0 + CGFloat(min(0.10, audio * 0.10))
        // Natural blink (~140ms every 4.2 seconds)
        let blinkCycle = time.truncatingRemainder(dividingBy: 4.2)
        let blinking = !reduce && (phase == .listening || phase == .acting) && blinkCycle > 4.06
        let eyeShiftX: CGFloat = phase == .thinking ? 1.4 : (phase == .acting ? 0.8 : 0)
        let eyeShiftY: CGFloat = phase == .thinking ? -0.9 : (phase == .acting ? 0.5 : 0)

        Group {
            if !isIdle {
                ZStack {
                    VivicCloudShape()
                        .fill(VivicBrandStyle.primaryGradient)
                        .saturation(phase == .waiting ? 0.55 : 1.0)
                    VivicCloudShape()
                        .fill(VivicBrandStyle.innerBloom)
                    if phase == .thinking && !reduce {
                        let sweep = CGFloat((time.truncatingRemainder(dividingBy: 1.7)) / 1.7)
                        LinearGradient(
                            colors: [.clear, .white.opacity(0.60), .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: 12, height: 34)
                        .rotationEffect(.degrees(22))
                        .offset(x: -22 + 44 * sweep)
                        .mask(VivicCloudShape())
                    } else {
                        VivicCloudShape()
                            .fill(VivicBrandStyle.silkSheen)
                    }
                    // Dual crisp hairline border (legible on both pure white & deep black backdrops)
                    VivicCloudShape()
                        .stroke(Color.white.opacity(0.92), lineWidth: 1.1)
                    VivicCloudShape()
                        .stroke(
                            phase == .error ? Color(hex: 0xE11D48).opacity(0.85)
                                : (phase == .waiting ? Color(hex: 0xD97706).opacity(0.85) : VivicBrandStyle.eyeInk.opacity(0.22)),
                            lineWidth: phase == .error || phase == .waiting ? 1.1 : 0.55
                        )

                    // Expressive Vivic Cloud eyes (or crisp tiny stop glyph when hovering during active work)
                    if showStop {
                        RoundedRectangle(cornerRadius: 1.8)
                            .fill(Color.white)
                            .frame(width: 7.5, height: 7.5)
                            .shadow(color: VivicBrandStyle.eyeInk.opacity(0.45), radius: 1.0)
                            .offset(y: 1.8)
                    } else {
                        HStack(spacing: 3.4) {
                            cloudEye(blinking: blinking)
                            cloudEye(blinking: blinking)
                        }
                        .offset(x: 0.4 + eyeShiftX, y: 2.2 + eyeShiftY)
                    }
                }
                .frame(width: 30, height: 24)
                .shadow(color: Color.black.opacity(scheme == .dark ? 0.36 : 0.18), radius: 3.5, y: 1.5)
                .scaleEffect(scale)
                .offset(y: bob)
            }
        }
        .frame(width: 38, height: 32)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func cloudEye(blinking: Bool) -> some View {
        if phase == .speaking {
            // Happy soft curved smiling eyes while Vivic Live speaks
            Path { p in
                p.move(to: CGPoint(x: 0, y: 3.0))
                p.addQuadCurve(to: CGPoint(x: 4.0, y: 3.0), control: CGPoint(x: 2.0, y: 0.2))
            }
            .stroke(VivicBrandStyle.eyeInk, style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
            .frame(width: 4.0, height: 3.8)
        } else if blinking {
            Capsule()
                .fill(VivicBrandStyle.eyeInk)
                .frame(width: 3.4, height: 1.1)
        } else {
            Ellipse()
                .fill(VivicBrandStyle.eyeInk)
                .frame(width: 2.8, height: phase == .acting ? 3.5 : 4.2)
        }
    }
}

/// Pure frameless handwritten task notes drawn directly onto the quiet right desktop margin.
/// Zero background boxes, zero cards, zero buttons — looks like effortless pen notes on the screen.
public struct HandDrawnMarginTasksView: View {
    public let tasks: [MarginTaskSketch]
    public var strikeProgress: CGFloat = 1.0
    public var underlineProgress: CGFloat = 1.0

    @Environment(\.colorScheme) private var scheme

    public init(tasks: [MarginTaskSketch], strikeProgress: CGFloat = 1.0, underlineProgress: CGFloat = 1.0) {
        self.tasks = tasks
        self.strikeProgress = strikeProgress
        self.underlineProgress = underlineProgress
    }

    private var primaryInk: Color {
        scheme == .dark ? Color(hex: 0xF3F4F8) : Color(hex: 0x1E2330)
    }

    private var softInk: Color {
        scheme == .dark ? Color(hex: 0xF3F4F8).opacity(0.58) : Color(hex: 0x1E2330).opacity(0.54)
    }

    private var faintInk: Color {
        scheme == .dark ? Color(hex: 0xF3F4F8).opacity(0.86) : Color(hex: 0x161B26).opacity(0.84)
    }

    private var accentPen: Color {
        scheme == .dark ? Color(hex: 0xFF8364) : Color(hex: 0xE04F2E)
    }

    private var legibilityHalo: Color {
        scheme == .dark ? Color.black.opacity(0.80) : Color.white.opacity(0.98)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(tasks.prefix(6)) { task in
                row(task)
                    .transition(.opacity)
            }
        }
        .frame(width: 300, alignment: .leading)
        .animation(.spring(response: 0.34, dampingFraction: 0.88), value: tasks.map(\.id))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func row(_ task: MarginTaskSketch) -> some View {
        HStack(alignment: .top, spacing: 9) {
            glyph(for: task.kind)
                .frame(width: 18, height: 20)
                .padding(.top, 4)

            VStack(alignment: .leading, spacing: 2) {
                Text(task.title)
                    .font(SketchFont.hand(size: task.kind == .active ? 21 : 19.5, bold: task.kind == .active || task.kind == .done))
                    .foregroundStyle(textColor(for: task.kind))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .shadow(color: legibilityHalo, radius: 4, y: 0)
                    .shadow(color: legibilityHalo, radius: 9, y: 1)
                    .overlay(alignment: .center) {
                        // Hand-drawn squiggly strikethrough pen stroke sized to exact text width
                        if task.kind == .cancelled {
                            HandDrawnStrikeShape()
                                .trim(from: 0, to: strikeProgress)
                                .stroke(softInk, style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
                                .frame(height: 14)
                                .padding(.horizontal, -4)
                        }
                    }

                // Organic loose wavy pen underline right under the currently active task
                if task.kind == .active {
                    HandDrawnUnderlineShape()
                        .trim(from: 0, to: underlineProgress)
                        .stroke(accentPen.opacity(0.75), style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                        .frame(maxWidth: 210, maxHeight: 8)
                }

                if let note = task.note, !note.isEmpty, task.kind != .done, task.kind != .cancelled {
                    Text(note)
                        .font(SketchFont.hand(size: 14))
                        .foregroundStyle(task.kind == .urgent ? accentPen.opacity(0.82) : softInk)
                        .shadow(color: legibilityHalo, radius: 6, y: 1)
                        .transaction { $0.animation = nil }
                }
            }
        }
        .opacity(task.kind == .cancelled ? 0.52 : 1.0)
    }

    private func textColor(for kind: MarginTaskSketch.Kind) -> Color {
        switch kind {
        case .active: return primaryInk
        case .urgent: return accentPen
        case .queued: return primaryInk.opacity(0.84)
        case .done: return faintInk
        case .cancelled: return softInk
        }
    }

    @ViewBuilder
    private func glyph(for kind: MarginTaskSketch.Kind) -> some View {
        switch kind {
        case .done:
            HandDrawnCheckShape()
                .stroke(faintInk, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
        case .active:
            HandDrawnRightArrowShape()
                .stroke(accentPen, style: StrokeStyle(lineWidth: 2.1, lineCap: .round, lineJoin: .round))
        case .urgent:
            HandDrawnUpArrowShape()
                .stroke(accentPen, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
        case .queued, .cancelled:
            Circle()
                .fill(faintInk)
                .frame(width: 4.5, height: 4.5)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }
}

/// Organic Skydive-style hand-drawn oval + optional curved pen arrow & handwritten short note
/// drawn cleanly over an active target coordinate (zero mechanical rectangles or coordinate tags).
public struct HandDrawnTargetSketchView: View {
    public let center: CGPoint
    public let note: String?
    public let screenSize: CGSize
    public var drawProgress: CGFloat = 1.0

    @Environment(\.colorScheme) private var scheme

    public init(center: CGPoint, note: String?, screenSize: CGSize, drawProgress: CGFloat = 1.0) {
        self.center = center
        self.note = note
        self.screenSize = screenSize
        self.drawProgress = drawProgress
    }

    private var penColor: Color {
        scheme == .dark ? Color(hex: 0xFF8364) : Color(hex: 0xE04F2E)
    }

    private var haloColor: Color {
        scheme == .dark ? Color.black.opacity(0.7) : Color.white.opacity(0.9)
    }

    public var body: some View {
        let ovalW: CGFloat = 94
        let ovalH: CGFloat = 46
        // Place handwritten note gently above-left unless near left/top edge
        let placeRight = center.x < 210
        let placeBelow = center.y < 110
        let dx: CGFloat = placeRight ? 88 : -96
        let dy: CGFloat = placeBelow ? 42 : -40

        ZStack(alignment: .topLeading) {
            // Loose double-overlap hand-drawn marker oval around the click target
            HandDrawnOvalShape()
                .trim(from: 0, to: min(1.0, max(0.0, drawProgress)))
                .stroke(penColor.opacity(0.92), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                .frame(width: ovalW, height: ovalH)
                .position(center)
                .shadow(color: haloColor, radius: 5)

            if let note, !note.isEmpty, drawProgress > 0.25 {
                let arrowProgress = min(1.0, max(0.0, (drawProgress - 0.25) / 0.55))
                // Curved hand-drawn pointer arrow from handwritten note to the circled button
                Path { p in
                    let start = CGPoint(x: center.x + (placeRight ? 54 : -58), y: center.y + (placeBelow ? 28 : -26))
                    let end = CGPoint(x: center.x + (placeRight ? 36 : -38), y: center.y + (placeBelow ? 10 : -8))
                    let ctrl = CGPoint(x: (start.x + end.x) / 2, y: start.y + (placeBelow ? -8 : 8))
                    p.move(to: start)
                    p.addQuadCurve(to: end, control: ctrl)
                    let angle = atan2(end.y - ctrl.y, end.x - ctrl.x)
                    let head: CGFloat = 9
                    p.move(to: end)
                    p.addLine(to: CGPoint(x: end.x - head * cos(angle - 0.45), y: end.y - head * sin(angle - 0.45)))
                    p.move(to: end)
                    p.addLine(to: CGPoint(x: end.x - head * cos(angle + 0.45), y: end.y - head * sin(angle + 0.45)))
                }
                .trim(from: 0, to: arrowProgress)
                .stroke(penColor.opacity(0.9), style: StrokeStyle(lineWidth: 2.1, lineCap: .round, lineJoin: .round))
                .shadow(color: haloColor, radius: 4)

                Text(note)
                    .font(SketchFont.hand(size: 18, bold: true))
                    .foregroundStyle(penColor)
                    .lineLimit(1)
                    .frame(maxWidth: 160)
                    .rotationEffect(.degrees(placeRight ? 2 : -3))
                    .opacity(Double(min(1.0, max(0.0, (drawProgress - 0.35) / 0.45))))
                    .shadow(color: haloColor, radius: 3, x: 0, y: 0)
                    .shadow(color: haloColor, radius: 7, y: 1)
                    .position(
                        x: min(max(96, center.x + dx), max(96, screenSize.width - 96)),
                        y: min(max(32, center.y + dy), max(32, screenSize.height - 32))
                    )
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Organic Hand-Drawn Vector Strokes

public struct HandDrawnOvalShape: Shape {
    public init() {}
    public func path(in r: CGRect) -> Path {
        var p = Path()
        let w = r.width, h = r.height
        // Asymmetric organic loop with authentic slight pen overlap at top-right
        p.move(to: CGPoint(x: r.minX + w * 0.16, y: r.minY + h * 0.18))
        p.addCurve(
            to: CGPoint(x: r.minX + w * 0.96, y: r.minY + h * 0.44),
            control1: CGPoint(x: r.minX + w * 0.46, y: r.minY - h * 0.08),
            control2: CGPoint(x: r.minX + w * 0.92, y: r.minY + h * 0.06)
        )
        p.addCurve(
            to: CGPoint(x: r.minX + w * 0.44, y: r.maxY - h * 0.04),
            control1: CGPoint(x: r.maxX + w * 0.02, y: r.minY + h * 0.84),
            control2: CGPoint(x: r.minX + w * 0.76, y: r.maxY + h * 0.06)
        )
        p.addCurve(
            to: CGPoint(x: r.minX + w * 0.12, y: r.minY + h * 0.24),
            control1: CGPoint(x: r.minX + w * 0.04, y: r.maxY - h * 0.08),
            control2: CGPoint(x: r.minX - w * 0.04, y: r.minY + h * 0.56)
        )
        p.addQuadCurve(
            to: CGPoint(x: r.minX + w * 0.84, y: r.minY + h * 0.16),
            control: CGPoint(x: r.minX + w * 0.42, y: r.minY - h * 0.04)
        )
        return p
    }
}

struct HandDrawnUnderlineShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX + 1, y: r.midY + 1.5))
        p.addCurve(
            to: CGPoint(x: r.maxX - 2, y: r.midY - 0.8),
            control1: CGPoint(x: r.minX + r.width * 0.28, y: r.minY + 1),
            control2: CGPoint(x: r.minX + r.width * 0.65, y: r.maxY - 0.5)
        )
        return p
    }
}

struct HandDrawnStrikeShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.midY + 1.5))
        p.addCurve(
            to: CGPoint(x: r.minX + r.width * 0.56, y: r.midY - 1.2),
            control1: CGPoint(x: r.minX + r.width * 0.20, y: r.midY - 3.0),
            control2: CGPoint(x: r.minX + r.width * 0.38, y: r.midY + 3.2)
        )
        p.addCurve(
            to: CGPoint(x: r.maxX, y: r.midY - 1.5),
            control1: CGPoint(x: r.minX + r.width * 0.74, y: r.midY - 3.5),
            control2: CGPoint(x: r.minX + r.width * 0.88, y: r.midY + 2.2)
        )
        return p
    }
}

struct HandDrawnCheckShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX + r.width * 0.14, y: r.minY + r.height * 0.54))
        p.addQuadCurve(
            to: CGPoint(x: r.minX + r.width * 0.42, y: r.minY + r.height * 0.82),
            control: CGPoint(x: r.minX + r.width * 0.30, y: r.minY + r.height * 0.72)
        )
        p.addQuadCurve(
            to: CGPoint(x: r.maxX - r.width * 0.08, y: r.minY + r.height * 0.18),
            control: CGPoint(x: r.minX + r.width * 0.62, y: r.minY + r.height * 0.45)
        )
        return p
    }
}

struct HandDrawnRightArrowShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX + 1, y: r.midY + 0.5))
        p.addQuadCurve(
            to: CGPoint(x: r.maxX - 2, y: r.midY - 0.5),
            control: CGPoint(x: r.midX, y: r.midY - 1.2)
        )
        p.move(to: CGPoint(x: r.maxX - 7, y: r.midY - 4.8))
        p.addLine(to: CGPoint(x: r.maxX - 1.5, y: r.midY - 0.5))
        p.addLine(to: CGPoint(x: r.maxX - 7.5, y: r.midY + 4.4))
        return p
    }
}

struct HandDrawnUpArrowShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.midX, y: r.maxY - 2))
        p.addQuadCurve(
            to: CGPoint(x: r.midX, y: r.minY + 2),
            control: CGPoint(x: r.midX - 0.8, y: r.midY)
        )
        p.move(to: CGPoint(x: r.midX - 4.5, y: r.minY + 6.5))
        p.addLine(to: CGPoint(x: r.midX, y: r.minY + 1.8))
        p.addLine(to: CGPoint(x: r.midX + 4.5, y: r.minY + 6.5))
        return p
    }
}

private extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0
        )
    }
}
