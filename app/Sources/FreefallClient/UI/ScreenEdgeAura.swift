import AppKit
import QuartzCore
import SwiftUI

/// Visual phase of the full-screen ambient edge aura.
public enum AuraPhase: String, Equatable, Sendable, CaseIterable {
    case idle
    case listening
    case thinking
    case acting
    case speaking
    case waiting
    case interrupted
    case error

    public init(wire: String) {
        self = AuraPhase(rawValue: wire.lowercased()) ?? .idle
    }
}

/// User-adjustable edge glow intensity (Settings > 界面与光效).
public enum AuraIntensity: String, CaseIterable, Sendable {
    case off
    case subtle
    case standard
    case vivid

    public var label: String {
        switch self {
        case .off: return "关闭"
        case .subtle: return "柔和"
        case .standard: return "标准"
        case .vivid: return "醒目"
        }
    }

    public var multiplier: CGFloat {
        switch self {
        case .off: return 0
        case .subtle: return 0.58
        case .standard: return 1.0
        case .vivid: return 1.38
        }
    }
}

/// GPU-composited Core Animation edge-only ambient glow layer.
///
/// Architectural guarantees:
/// - Draws ONLY four thin perimeter strips + an orbiting luminous filament +
///   an optional directional focus flare near the active click/type point.
/// - Never renders a full-screen translucent fill (minimal compositor cost,
///   zero content washout).
/// - Lives inside `OverlayPanel` (`ignoresMouseEvents = true`, same process
///   excluded by `Capture.displayFilter`), so ScreenCaptureKit never sees it.
/// - Honors Reduce Motion (`NSWorkspace.shared.accessibilityDisplayShouldReduceMotion`).
public struct ScreenEdgeAuraView: NSViewRepresentable {
    public var phase: AuraPhase
    public var intensity: Double
    public var setting: AuraIntensity
    public var micLevel: Double
    public var speakerLevel: Double
    /// Focus point in local screen coordinates (top-left origin), nil if none.
    public var focusPoint: CGPoint?
    public var screenSize: CGSize

    public init(phase: AuraPhase, intensity: Double, setting: AuraIntensity,
                micLevel: Double, speakerLevel: Double, focusPoint: CGPoint?, screenSize: CGSize) {
        self.phase = phase
        self.intensity = intensity
        self.setting = setting
        self.micLevel = micLevel
        self.speakerLevel = speakerLevel
        self.focusPoint = focusPoint
        self.screenSize = screenSize
    }

    public func makeNSView(context: Context) -> AuraCALayerView {
        AuraCALayerView()
    }

    public func updateNSView(_ view: AuraCALayerView, context: Context) {
        view.update(
            phase: phase,
            intensity: intensity,
            setting: setting,
            micLevel: micLevel,
            speakerLevel: speakerLevel,
            focusPoint: focusPoint,
            screenSize: screenSize
        )
    }
}

/// Pure Core Animation view for silky 60fps edge-only glow without SwiftUI diffing.
public final class AuraCALayerView: NSView {
    private let topEdge = CAGradientLayer()
    private let bottomEdge = CAGradientLayer()
    private let leftEdge = CAGradientLayer()
    private let rightEdge = CAGradientLayer()
    private let rimLayer = CAShapeLayer()
    private let orbitContainer = CALayer()
    private let orbitGradient = CAGradientLayer()
    private let orbitMask = CAShapeLayer()
    private let focusFlare = CAGradientLayer()

    private var lastPhase: AuraPhase = .idle
    private var lastSetting: AuraIntensity = .standard
    private var lastIsDark: Bool? = nil
    private var lastOrbitDuration: Double = 0
    private var lastIntensityQ: Int = -1
    private var lastFocusQ: CGPoint? = nil
    private var lastSize: CGSize = .zero
    private var lastThickness: CGFloat = 0
    private var isOrbiting = false

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        setupLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        setupLayers()
    }

    public override var isFlipped: Bool { true }
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func setupLayers() {
        guard let root = layer else { return }

        // Four thin inward-feathered edge gradients (never covering the screen center)
        topEdge.startPoint = CGPoint(x: 0.5, y: 0.0)
        topEdge.endPoint = CGPoint(x: 0.5, y: 1.0)
        bottomEdge.startPoint = CGPoint(x: 0.5, y: 1.0)
        bottomEdge.endPoint = CGPoint(x: 0.5, y: 0.0)
        leftEdge.startPoint = CGPoint(x: 0.0, y: 0.5)
        leftEdge.endPoint = CGPoint(x: 1.0, y: 0.5)
        rightEdge.startPoint = CGPoint(x: 1.0, y: 0.5)
        rightEdge.endPoint = CGPoint(x: 0.0, y: 0.5)

        for g in [topEdge, bottomEdge, leftEdge, rightEdge] {
            g.locations = [0.0, 0.35, 1.0]
            g.opacity = 0
            root.addSublayer(g)
        }

        // Crisp 2pt inner luminous hairline
        rimLayer.fillColor = NSColor.clear.cgColor
        rimLayer.lineWidth = 2.0
        rimLayer.opacity = 0
        root.addSublayer(rimLayer)

        // Orbiting specular beam clipped strictly to the perimeter stroke
        orbitGradient.type = .conic
        orbitGradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        orbitGradient.endPoint = CGPoint(x: 1.0, y: 0.5)
        orbitContainer.addSublayer(orbitGradient)
        orbitMask.fillColor = NSColor.clear.cgColor
        orbitMask.strokeColor = NSColor.white.cgColor
        orbitMask.lineWidth = 5.0
        orbitContainer.mask = orbitMask
        orbitContainer.opacity = 0
        root.addSublayer(orbitContainer)

        // Directional focus flare pinned to the nearest screen edge during actions
        focusFlare.type = .radial
        focusFlare.startPoint = CGPoint(x: 0.5, y: 0.5)
        focusFlare.endPoint = CGPoint(x: 1.0, y: 1.0)
        focusFlare.opacity = 0
        root.addSublayer(focusFlare)
    }

    public override func layout() {
        super.layout()
        layoutEdges(for: bounds.size, thickness: lastThickness > 0 ? lastThickness : 22)
    }

    private func layoutEdges(for size: CGSize, thickness: CGFloat) {
        guard size.width > 10, size.height > 10 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        topEdge.frame = CGRect(x: 0, y: 0, width: size.width, height: thickness)
        bottomEdge.frame = CGRect(x: 0, y: size.height - thickness, width: size.width, height: thickness)
        leftEdge.frame = CGRect(x: 0, y: 0, width: thickness, height: size.height)
        rightEdge.frame = CGRect(x: size.width - thickness, y: 0, width: thickness, height: size.height)

        let corner: CGFloat = 12
        let insetRect = CGRect(origin: .zero, size: size).insetBy(dx: 1.5, dy: 1.5)
        let path = CGPath(roundedRect: insetRect, cornerWidth: corner, cornerHeight: corner, transform: nil)
        rimLayer.frame = CGRect(origin: .zero, size: size)
        rimLayer.path = path

        orbitContainer.frame = CGRect(origin: .zero, size: size)
        let diag = hypot(size.width, size.height)
        orbitGradient.bounds = CGRect(x: 0, y: 0, width: diag, height: diag)
        orbitGradient.position = CGPoint(x: size.width / 2, y: size.height / 2)
        orbitMask.frame = CGRect(origin: .zero, size: size)
        orbitMask.path = CGPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 2.5, dy: 2.5),
                                cornerWidth: corner, cornerHeight: corner, transform: nil)

        CATransaction.commit()
    }

    private func palette(for phase: AuraPhase) -> (primary: NSColor, secondary: NSColor, highlight: NSColor) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .vibrantDark]) != nil
        switch phase {
        case .listening:
            // Vivic Aqua-Mint -> Sky Blue
            return (
                NSColor(hex: isDark ? 0x12D8CF : 0x0EB8B0),
                NSColor(hex: isDark ? 0x4FB6F4 : 0x38A3E8),
                NSColor(hex: 0xE6FFFD)
            )
        case .thinking:
            // Vivic Sky -> Soft Orchid Pearl
            return (
                NSColor(hex: isDark ? 0x4FB6F4 : 0x3B9EE8),
                NSColor(hex: isDark ? 0xE58CFB : 0xC976E8),
                NSColor(hex: 0xFFE6FF)
            )
        case .acting:
            // Vivic Orchid -> Iris Violet + Sky Pearl (brand-unified, zero harsh brick-red clash)
            return (
                NSColor(hex: isDark ? 0xE58CFB : 0xB86CE0),
                NSColor(hex: isDark ? 0x4FB6F4 : 0x43A0E6),
                NSColor(hex: 0xFFE6FF)
            )
        case .speaking:
            // Vivic Mint -> Sky Pearl
            return (
                NSColor(hex: isDark ? 0x12D8CF : 0x10BEB6),
                NSColor(hex: isDark ? 0x4FB6F4 : 0x43A0E6),
                NSColor(hex: 0xE6FFFD)
            )
        case .waiting:
            // Calm Amber-Gold (safety confirmation stays unmistakably distinct)
            return (
                NSColor(hex: isDark ? 0xFBBF24 : 0xD97706),
                NSColor(hex: isDark ? 0xFDE68A : 0xF59E0B),
                NSColor(hex: 0xFFFBEB)
            )
        case .interrupted:
            return (
                NSColor(hex: 0x8B68D4),
                NSColor(hex: 0xE58CFB),
                NSColor(hex: 0xFFE6FF)
            )
        case .error:
            return (
                NSColor(hex: 0xE11D48),
                NSColor(hex: 0xF43F5E),
                NSColor(hex: 0xFFE4E6)
            )
        case .idle:
            return (.clear, .clear, .clear)
        }
    }

    public func update(phase: AuraPhase, intensity: Double, setting: AuraIntensity,
                       micLevel: Double, speakerLevel: Double, focusPoint: CGPoint?, screenSize: CGSize) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .vibrantDark]) != nil
        let active = phase != .idle && setting != .off && intensity > 0.01
        let mult = setting.multiplier
        let reduce = Theme.Motion.reduce

        let audioBoost: CGFloat = {
            switch phase {
            case .listening: return CGFloat(min(1.0, max(0.0, micLevel))) * 0.40
            case .speaking: return CGFloat(min(1.0, max(0.0, speakerLevel))) * 0.45
            default: return 0
            }
        }()
        let intQ = Int(round((intensity + Double(audioBoost)) * 40))
        let fpQ = focusPoint.map { CGPoint(x: ($0.x / 8).rounded() * 8, y: ($0.y / 8).rounded() * 8) }
        let styleChanged = phase != lastPhase || setting != lastSetting || lastIsDark != isDark
        let sizeChanged = abs(screenSize.width - lastSize.width) > 1 || abs(screenSize.height - lastSize.height) > 1
        if !styleChanged && !sizeChanged && intQ == lastIntensityQ && fpQ == lastFocusQ {
            return
        }
        lastIntensityQ = intQ
        lastFocusQ = fpQ

        let thickness: CGFloat = active
            ? max(20, min(52, (24 + 16 * CGFloat(intensity) + 12 * audioBoost) * min(1.20, mult)))
            : 20

        if sizeChanged || abs(thickness - lastThickness) > 1.5 {
            lastSize = screenSize
            lastThickness = thickness
            layoutEdges(for: bounds.size.width > 10 ? bounds.size : screenSize, thickness: thickness)
        }

        let colors = palette(for: phase)
        let baseOpacity = active ? Float(min(0.56, (0.16 + 0.24 * CGFloat(intensity) + 0.18 * audioBoost) * mult)) : 0.0
        let rimOpacity = active ? Float(min(0.32, (0.12 + 0.14 * CGFloat(intensity) + 0.10 * audioBoost) * mult)) : 0.0

        CATransaction.begin()
        CATransaction.setAnimationDuration(styleChanged ? (phase == .interrupted ? 0.18 : 0.26) : 0.10)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0))

        let edgeColors: [CGColor] = [
            colors.primary.withAlphaComponent(0.32).cgColor,
            colors.secondary.withAlphaComponent(0.10).cgColor,
            NSColor.clear.cgColor,
        ]
        for g in [topEdge, bottomEdge, leftEdge, rightEdge] {
            if styleChanged { g.colors = edgeColors }
            g.opacity = baseOpacity
        }

        rimLayer.strokeColor = colors.primary.withAlphaComponent(0.28).cgColor
        rimLayer.lineWidth = 1.1
        rimLayer.opacity = rimOpacity

        let shouldOrbit = active && !reduce && (phase == .thinking || phase == .acting || phase == .speaking)
        let desiredOrbitDur: Double = phase == .acting ? 2.6 : 3.4
        if styleChanged {
            orbitGradient.colors = [
                NSColor.clear.cgColor,
                colors.secondary.withAlphaComponent(0.32).cgColor,
                colors.highlight.withAlphaComponent(0.88).cgColor,
                colors.primary.withAlphaComponent(0.70).cgColor,
                NSColor.clear.cgColor,
            ]
            orbitGradient.locations = [0.0, 0.10, 0.16, 0.24, 0.38]
        }
        orbitContainer.opacity = shouldOrbit ? Float(min(0.85, 0.64 * mult)) : 0
        if shouldOrbit && (!isOrbiting || abs(desiredOrbitDur - lastOrbitDuration) > 0.1) {
            orbitGradient.removeAnimation(forKey: "vivic.aura.orbit")
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0.0
            spin.toValue = Double.pi * 2.0
            spin.duration = desiredOrbitDur
            spin.repeatCount = .infinity
            orbitGradient.add(spin, forKey: "vivic.aura.orbit")
            isOrbiting = true
            lastOrbitDuration = desiredOrbitDur
        } else if !shouldOrbit && isOrbiting {
            orbitGradient.removeAnimation(forKey: "vivic.aura.orbit")
            isOrbiting = false
            lastOrbitDuration = 0
        }

        // Whisper directional edge glow near active target (softer, refined)
        if active, phase == .acting, let fp = focusPoint, bounds.width > 20, bounds.height > 20 {
            let clampedX = min(max(0, fp.x), bounds.width)
            let clampedY = min(max(0, fp.y), bounds.height)
            let dLeft = clampedX, dRight = bounds.width - clampedX
            let dTop = clampedY, dBottom = bounds.height - clampedY
            let m = min(min(dLeft, dRight), min(dTop, dBottom))
            let anchor: CGPoint
            if m == dTop { anchor = CGPoint(x: clampedX, y: 0) }
            else if m == dBottom { anchor = CGPoint(x: clampedX, y: bounds.height) }
            else if m == dLeft { anchor = CGPoint(x: 0, y: clampedY) }
            else { anchor = CGPoint(x: bounds.width, y: clampedY) }

            let flareW: CGFloat = 240, flareH: CGFloat = 84
            focusFlare.frame = CGRect(x: anchor.x - flareW / 2, y: anchor.y - flareH / 2, width: flareW, height: flareH)
            focusFlare.colors = [
                (isDark ? colors.highlight : colors.primary).withAlphaComponent(isDark ? 0.56 : 0.48).cgColor,
                colors.secondary.withAlphaComponent(0.24).cgColor,
                NSColor.clear.cgColor,
            ]
            focusFlare.opacity = Float(min(0.76, 0.60 * mult))
        } else {
            focusFlare.opacity = 0
        }

        CATransaction.commit()
        lastPhase = phase
        lastSetting = setting
        lastIsDark = isDark
    }
}
