import AppKit
import SwiftUI

/// Transparent panel covering one screen at screen-saver level. Click-through
/// everywhere except over a pill (stop, cancel, now): `OverlayController`
/// turns mouse events on only while the pointer is over one. Never activates
/// Freefall. `sharingType = .none` keeps it out of ScreenCaptureKit unless the
/// user lets the model see Freefall.
final class OverlayPanel: NSPanel {
    let displayID: CGDirectDisplayID

    init(screen: NSScreen, displayID: CGDirectDisplayID) {
        self.displayID = displayID
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        // Keep visible in user screen recordings (QuickTime, etc.); `Capture.swift` already excludes
        // this app's PID via `SCContentFilter` so the model never sees the overlay unless allowed.
        sharingType = .readOnly
        setFrame(screen.frame, display: false)
    }
    /// Drive mode lets clicks through this window only while it ignores mouse events.
    override var ignoresMouseEvents: Bool {
        didSet { OwnWindows.set(windowNumber, ignoresMouseEvents: ignoresMouseEvents) }
    }
    override var canBecomeKey: Bool { true }  // Return / Esc on the confirmation pill
    override var canBecomeMain: Bool { false }
}

struct PillFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let n = nextValue()
        if !n.isNull { value = n }
    }
}

struct CloudFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let n = nextValue()
        if !n.isNull { value = n }
    }
}

/// Everything drawn on one screen: ink, trail, ripple, buddy, bubble, pill.
struct OverlayRootView: View {
    @ObservedObject var model: BuddyModel
    /// Quartz origin of this screen (global points, top-left).
    let origin: CGPoint
    let size: CGSize
    let cloudX: CGFloat
    let cloudY: CGFloat
    let menuBarHeight: CGFloat

    func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - origin.x, y: p.y - origin.y) }

    var body: some View {
        let pose = model.pose
        let tip = local(pose.tip)
        let center = CGPoint(x: tip.x + Theme.Buddy.tipToCenter.width, y: tip.y + Theme.Buddy.tipToCenter.height)
        let onThisScreen = CGRect(origin: .zero, size: size).insetBy(dx: -60, dy: -60).contains(tip)
        let localFocus: CGPoint? = model.auraFocus.flatMap { fp in
            let p = local(fp)
            return CGRect(origin: .zero, size: size).insetBy(dx: -80, dy: -80).contains(p) ? p : nil
        }
        let isPrimary = abs(origin.x) < 1 && abs(origin.y) < 1
        let isLiveActive = model.auraPhase != .idle || model.state != .idle || !model.cloudStatus.isEmpty || model.confirm != nil
        let isBusy = model.state == .working || model.state == .thinking

        ZStack(alignment: .topLeading) {
            Color.clear
            if !model.driveRealCursor {
                ScreenEdgeAuraView(
                    phase: model.auraPhase,
                    intensity: model.auraIntensity,
                    setting: model.auraSetting,
                    micLevel: model.micLevel,
                    speakerLevel: model.speakerLevel,
                    focusPoint: localFocus,
                    screenSize: size
                )
                .frame(width: size.width, height: size.height)
                .allowsHitTesting(false)
            }

            // Clickable top Vivic Cloud inside the menu bar (or right of the notch on notched MacBooks),
            // leaving the entire browser tab bar and screen bottom completely spotless like Skydive.
            if isPrimary && isLiveActive {
                PresenceDotView(
                    phase: model.auraPhase,
                    micLevel: model.micLevel,
                    speakerLevel: model.speakerLevel,
                    time: pose.time,
                    active: true,
                    showStop: model.cloudHovering && isBusy
                )
                .contentShape(Rectangle().inset(by: -4))
                .onTapGesture { model.onCloudTap?() }
                .background(GeometryReader { g in
                    Color.clear.preference(key: CloudFrameKey.self, value: g.frame(in: .named("overlay")))
                })
                .onDisappear { model.cloudRect = nil; model.cloudHovering = false }
                .position(x: cloudX, y: cloudY)

                if model.confirm == nil && !model.cloudStatus.isEmpty {
                    HStack(spacing: 6) {
                        if model.state == .error {
                            Circle().fill(Theme.Palette.cutaway).frame(width: 5.5, height: 5.5)
                        }
                        Text(model.cloudStatus)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
                    .shadow(color: Color.black.opacity(0.12), radius: 8, y: 3)
                    .frame(maxWidth: 320)
                    .allowsHitTesting(false)
                    .position(x: min(max(180, cloudX), max(180, size.width - 180)), y: menuBarHeight + 19)
                    .animation(Theme.Motion.snappy, value: model.cloudStatus)
                }
            }

            // Keep desktop spotless: NEVER draw red ovals or text on every normal click.
            // Hand-drawn target annotation ONLY appears when awaiting genuine high-risk user confirmation.
            if let confirm = model.confirm,
               let fp = localFocus ?? (onThisScreen ? tip : nil) {
                HandDrawnTargetSketchView(center: fp, note: String(confirm.summary.prefix(14)), screenSize: size)
            }

            if !model.ink.isEmpty { InkLayer(inks: model.ink, origin: origin, time: pose.time) }
            // Tapered pearlescent comet ribbon trailing the real system cursor during Drive glides
            // (or the virtual cursor during Background/Guide flights), with subtle white outer halo.
            let ribbonPoints: [CGPoint] = model.driveRealCursor
                ? model.driveTrail.map { local($0) }
                : pose.trail.map { local($0.point) }
            if ribbonPoints.count >= 2 && !Theme.Motion.reduce {
                Canvas { ctx, _ in
                    for i in 0..<(ribbonPoints.count - 1) {
                        // In Drive mode oldest is index 0, newest is last; virtual trail is newest-first.
                        let tNorm = model.driveRealCursor
                            ? Double(i + 1) / Double(max(1, ribbonPoints.count - 1))
                            : 1.0 - Double(i) / Double(max(1, ribbonPoints.count - 1))
                        var seg = Path()
                        seg.move(to: ribbonPoints[i])
                        seg.addLine(to: ribbonPoints[i + 1])
                        let w = max(0.8, CGFloat((model.driveRealCursor ? 4.2 : 2.8) * tNorm))
                        if model.driveRealCursor {
                            ctx.stroke(seg, with: .color(Color.white.opacity(0.45 * tNorm)),
                                       style: StrokeStyle(lineWidth: w + 1.8, lineCap: .round))
                        }
                        let col = tNorm > 0.5 ? VivicBrandStyle.sky : VivicBrandStyle.orchid
                        ctx.stroke(seg, with: .color(col.opacity((model.driveRealCursor ? 0.68 : 0.38) * tNorm)),
                                   style: StrokeStyle(lineWidth: w, lineCap: .round))
                    }
                }
                .allowsHitTesting(false)
            }
            // Crisp dual-stroke pearlescent click ripple (32pt, 2pt width, 0.45s; legible on light & dark UI)
            if let r = model.ripple {
                let k = max(0, (pose.time - r.time) / 0.45)
                if k <= 1.0 {
                    let ease = 1.0 - pow(1.0 - k, 3.0)
                    let scale = 0.30 + 0.85 * ease
                    let alpha = max(0, 0.88 * (1.0 - k))
                    ZStack {
                        Circle()
                            .stroke(Color.white.opacity(0.75 * (1.0 - k)), lineWidth: 3.4)
                        Circle()
                            .stroke(VivicBrandStyle.primaryGradient, lineWidth: 2.0)
                    }
                    .frame(width: 32, height: 32)
                    .scaleEffect(scale)
                    .opacity(alpha)
                    .position(local(r.point))
                    .allowsHitTesting(false)
                }
            }
            // Compact colorful hollow Computer-Use-style AI cursor: shown in Background/Guide/Dry-run modes
            // (hidden in Drive mode where macOS draws the real system cursor on top of all overlays — never double cursors).
            if model.visible && !model.driveRealCursor && onThisScreen {
                let pressScale: CGFloat = {
                    guard let r = model.ripple else { return 1.0 }
                    let dt = pose.time - r.time
                    guard dt >= 0 && dt < 0.22 else { return 1.0 }
                    // Quick 80ms tactile press detent (0.90) -> 140ms crisp release
                    return dt < 0.08 ? (1.0 - 0.10 * CGFloat(dt / 0.08)) : (0.90 + 0.10 * CGFloat((dt - 0.08) / 0.14))
                }()
                let clampedTilt = max(-6.0, min(6.0, pose.tilt * 0.22))
                let subtleLift = 1.0 + (pose.scale - 1.0) * 0.30
                BuddyView(state: model.state, micLevel: model.micLevel, time: pose.time, breath: pose.breath,
                          burst: model.burstStart.map { pose.time - $0 })
                    .scaleEffect(subtleLift * pressScale, anchor: UnitPoint(x: 3 / 28, y: 3 / 28))
                    .rotationEffect(.degrees(clampedTilt), anchor: UnitPoint(x: 3 / 28, y: 3 / 28))
                    .position(x: tip.x - 3 + 14 + pose.shake, y: tip.y - 3 + 14)
                    .allowsHitTesting(false)
                if !model.voiceOnlyMinimal, let b = model.bubble {
                    let flip = center.x + 24 + 240 > size.width
                    let w: CGFloat = 264, h: CGFloat = 140
                    let x = flip ? center.x - 16 - w / 2 : center.x + 16 + w / 2
                    SpeechBubble(bubble: b, time: pose.time, tailOnLeft: !flip)
                        .frame(width: w, height: h, alignment: flip ? .trailing : .leading)
                        .position(x: x, y: center.y)
                        .allowsHitTesting(false)
                }
            }
            // High-risk confirmation pill anchored directly beneath the top Vivic Cloud (no bottom caption bar).
            if model.confirm != nil && isPrimary {
                PillContent(model: model, time: pose.time)
                    .background(GeometryReader { g in
                        Color.clear.preference(key: PillFrameKey.self, value: g.frame(in: .named("overlay")))
                    })
                    .frame(width: 600, height: 60)
                    .position(x: min(max(300, cloudX), max(300, size.width - 300)), y: menuBarHeight + 28)
                    .onDisappear { model.pillRect = nil }
            }
        }
        .coordinateSpace(name: "overlay")
        .frame(width: size.width, height: size.height)
        .onPreferenceChange(PillFrameKey.self) { r in
            model.pillRect = r.isNull ? nil : r.offsetBy(dx: origin.x, dy: origin.y)
        }
        .onPreferenceChange(CloudFrameKey.self) { r in
            guard isPrimary else { return }
            model.cloudRect = r.isNull ? nil : r.offsetBy(dx: origin.x, dy: origin.y)
        }
        .accessibilityHidden(model.confirm == nil)
    }
}

/// All ink on one screen, drawn in one canvas. Shapes are clipped to their
/// `clip` rects (the target app's windows); labels are not, so a label next
/// to a window edge stays readable.
struct InkLayer: View {
    let inks: [BuddyModel.Ink]
    let origin: CGPoint
    let time: Double

    var body: some View {
        Canvas { ctx, size in
            for ink in inks {
                var c = ctx
                c.opacity = ink.opacity(at: time)
                let r = ink.rect.offsetBy(dx: -origin.x, dy: -origin.y)
                if let clip = ink.clip, ink.shape != "label" {
                    var p = Path()
                    for w in clip { p.addRect(w.offsetBy(dx: -origin.x, dy: -origin.y)) }
                    c.clip(to: p)
                }
                switch ink.shape {
                case "circle", "highlight":
                    let p = HandDrawnOvalShape().path(in: r.insetBy(dx: -5, dy: -4))
                    c.stroke(p, with: .color(ink.color), style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
                case "arrow":
                    guard let e = ink.end else { continue }
                    Self.arrow(&c, from: r.origin, to: CGPoint(x: e.x - origin.x, y: e.y - origin.y), color: ink.color)
                case "label":
                    Self.label(&c, ink.text ?? "", near: r, size: size, color: ink.color)
                case "text":
                    c.draw(c.resolve(Text(ink.text ?? "").font(SketchFont.hand(size: 18, bold: true)).foregroundColor(ink.color)),
                           at: CGPoint(x: r.midX, y: r.midY))
                default:  // rect (inspect)
                    let p = HandDrawnOvalShape().path(in: r.insetBy(dx: -4, dy: -4))
                    c.stroke(p, with: .color(ink.color),
                             style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                }
            }
        }
        .allowsHitTesting(false)
    }

    static func arrow(_ c: inout GraphicsContext, from a: CGPoint, to b: CGPoint, color: Color) {
        let angle = atan2(b.y - a.y, b.x - a.x), head: CGFloat = 14
        var line = Path()
        line.move(to: a)
        line.addLine(to: CGPoint(x: b.x - cos(angle) * head * 0.6, y: b.y - sin(angle) * head * 0.6))
        c.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 3, lineCap: .round))
        var tip = Path()
        tip.move(to: b)
        tip.addLine(to: CGPoint(x: b.x - cos(angle - .pi / 7) * head, y: b.y - sin(angle - .pi / 7) * head))
        tip.addLine(to: CGPoint(x: b.x - cos(angle + .pi / 7) * head, y: b.y - sin(angle + .pi / 7) * head))
        tip.closeSubpath()
        c.fill(tip, with: .color(color))
    }

    /// A bubble below the target (above it near the bottom edge), kept on screen.
    static func label(_ c: inout GraphicsContext, _ text: String, near r: CGRect, size: CGSize, color: Color) {
        guard !text.isEmpty else { return }
        let t = c.resolve(Text(text).font(Theme.Typography.headline).foregroundColor(.white))
        let m = t.measure(in: CGSize(width: 280, height: 60))
        let w = m.width + 20, h = m.height + 10
        let below = r.maxY + 10 + h < size.height
        let x = min(max(8, r.midX - w / 2), size.width - w - 8)
        let y = below ? r.maxY + 10 : r.minY - 10 - h
        let box = CGRect(x: x, y: y, width: w, height: h)
        c.fill(Path(roundedRect: box, cornerRadius: h / 2), with: .color(color))
        c.draw(t, in: box.insetBy(dx: 10, dy: 5))
    }
}

/// Confirmation pill when a confirm is pending, else the label pill.
struct PillContent: View {
    @ObservedObject var model: BuddyModel
    let time: Double
    var body: some View {
        Group {
            if let c = model.confirm {
                ConfirmPill(summary: c.summary, remaining: c.remaining(at: time), total: c.total, hovering: c.hoverStart != nil,
                            onApprove: { model.answerConfirm(true) }, onCancel: { model.answerConfirm(false) })
                    .onHover { model.hoverConfirm($0) }
            } else if model.state != .idle && !model.labelText.isEmpty {
                LabelPill(state: model.state, text: model.labelText, time: time, onStop: { model.onStop?() })
            }
        }
        .animation(Theme.Motion.snappy, value: model.state)
    }
}

/// Owns the overlay windows and steps the model at 60 Hz.
public final class OverlayController {
    public let model: BuddyModel
    /// The drawing layer: shapes, ink and the answer card (DrawOverlay.swift).
    public let drawing = DrawOverlayController()
    var panels: [OverlayPanel] = []
    var timer: Timer?
    var observer: NSObjectProtocol?

    public init(model: BuddyModel = BuddyModel()) {
        self.model = model
    }

    public func show() {
        drawing.show()
        rebuild()
        timer?.invalidate()
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.step() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.drawing.rebuild()
                self?.rebuild()
            }
        }
    }

    public func hide() {
        timer?.invalidate()
        timer = nil
        panels.forEach { $0.orderOut(nil) }
        OwnWindows.setTakingClicks([])
        drawing.hide()
    }

    /// Let the model see Freefall: updates `visibleToCapture` (note panels remain `.readOnly` for user recordings
    /// while `Capture.swift` filters out our own PID from ScreenCaptureKit frames unless `visibleToCapture` is true).
    public func setVisibleToCapture(_ on: Bool) {
        visibleToCapture = on
        panels.forEach { $0.sharingType = .readOnly }
    }

    /// True when the user lets the model see Freefall: then anything on the
    /// pill can reach the model through a frame.
    public private(set) var visibleToCapture = false

    /// Window numbers to exclude from capture by id (belt and braces).
    public var windowNumbers: [Int] { panels.map(\.windowNumber) }

    func rebuild() {
        for p in panels {
            p.orderOut(nil)
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: false)  // the number may go to another window of ours
        }
        panels = NSScreen.screens.map { screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            let p = OverlayPanel(screen: screen, displayID: id)
            p.sharingType = .readOnly
            let b = CGDisplayBounds(id)
            let menuBarH = max(24.0, CGFloat(screen.frame.maxY - screen.visibleFrame.maxY))
            let cloudY = max(13.0, menuBarH / 2.0)
            let cloudX: CGFloat = {
                if let auxRight = screen.auxiliaryTopRightArea, auxRight.width > 60 {
                    // Notched MacBook: tuck just to the right of the camera housing inside the menu bar.
                    return max(b.width / 2.0 + 24.0, b.width - auxRight.width + 24.0)
                }
                return b.width / 2.0
            }()
            let host = NSHostingView(rootView: OverlayRootView(
                model: model, origin: b.origin, size: b.size,
                cloudX: cloudX, cloudY: cloudY, menuBarHeight: menuBarH
            ))
            p.contentView = host
            p.orderFrontRegardless()
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: p.ignoresMouseEvents)
            return p
        }
    }

    func step() {
        let pointer = Displays.pointer
        model.advance(pointer: pointer)
        drawing.step(pointer: pointer, now: model.pose.time)
        // Clicks pass through except over a pill or the top Vivic cloud.
        let pill = model.pillRect?.insetBy(dx: -2, dy: -2)
        let cloud = model.cloudRect?.insetBy(dx: -4, dy: -4)
        model.cloudHovering = cloud?.contains(pointer) == true
        let hitRects = [pill, cloud].compactMap { $0 }
        // Interactive regions take clicks once the pointer reaches them.
        OwnWindows.setTakingClicks(hitRects)
        let overHit = hitRects.contains { $0.contains(pointer) }
        for p in panels where p.ignoresMouseEvents == overHit {
            p.ignoresMouseEvents = !overHit
        }
    }
}
