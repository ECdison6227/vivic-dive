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
        sharingType = .none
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
        let isLiveActive = model.auraPhase != .idle || model.state != .idle

        ZStack(alignment: .topLeading) {
            Color.clear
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

            // Clickable top Vivic Cloud beneath the menu bar: shown & clickable while active (never blocks browser tabs when idle).
            if isPrimary && isLiveActive {
                PresenceDotView(
                    phase: model.auraPhase,
                    micLevel: model.micLevel,
                    speakerLevel: model.speakerLevel,
                    time: pose.time,
                    active: true
                )
                .contentShape(Rectangle().inset(by: -6))
                .onTapGesture { model.onCloudTap?() }
                .background(GeometryReader { g in
                    Color.clear.preference(key: CloudFrameKey.self, value: g.frame(in: .named("overlay")))
                })
                .onDisappear { model.cloudRect = nil }
                .position(x: size.width / 2, y: 36)
            }

            // Keep desktop spotless: NEVER draw red ovals or text on every normal click.
            // Hand-drawn target annotation ONLY appears when awaiting genuine high-risk user confirmation.
            if let confirm = model.confirm,
               let fp = localFocus ?? (onThisScreen ? tip : nil) {
                HandDrawnTargetSketchView(center: fp, note: String(confirm.summary.prefix(14)), screenSize: size)
            }

            if !model.ink.isEmpty { InkLayer(inks: model.ink, origin: origin, time: pose.time) }
            // Tapered pearlescent Vivic comet ribbon (only during longer flights, never noisy dots)
            if pose.trail.count >= 2 && !Theme.Motion.reduce {
                Canvas { ctx, _ in
                    let pts = pose.trail.map { local($0.point) }
                    for i in 0..<(pts.count - 1) {
                        let frac = Double(i) / Double(max(1, pts.count - 1))
                        var seg = Path()
                        seg.move(to: pts[i])
                        seg.addLine(to: pts[i + 1])
                        let w = max(0.5, CGFloat(2.8 * (1.0 - frac)))
                        let col = frac < 0.5 ? VivicBrandStyle.sky : VivicBrandStyle.orchid
                        ctx.stroke(seg, with: .color(col.opacity(0.38 * (1.0 - frac))),
                                   style: StrokeStyle(lineWidth: w, lineCap: .round))
                    }
                }
                .allowsHitTesting(false)
            }
            // Delicate pearlescent Vivic click ripple (8pt -> 24pt in 380ms)
            if let r = model.ripple {
                let k = max(0, (pose.time - r.time) / 0.38)
                if k <= 1.0 {
                    Circle()
                        .stroke(VivicBrandStyle.primaryGradient, lineWidth: 1.35)
                        .frame(width: 24, height: 24)
                        .scaleEffect(0.35 + 0.85 * k)
                        .opacity(max(0, 0.62 * (1 - k)))
                        .position(local(r.point))
                        .allowsHitTesting(false)
                }
            }
            // Dedicated Vivic pearlescent gradient AI cursor: shown in Background/Guide modes
            // (hidden in Drive mode where the real macOS system cursor itself glides smoothly — never double cursors).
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
            // Skydive-style ultra-minimal bottom-center caption & stop pill (shown on primary screen
            // whenever active, speaking/answering, or awaiting confirmation; never steals focus).
            if isPrimary && model.confirm == nil && (model.state != .idle || model.bubble != nil) {
                SkydiveCaptionBar(model: model, time: pose.time)
                    .background(GeometryReader { g in
                        Color.clear.preference(key: PillFrameKey.self, value: g.frame(in: .named("overlay")))
                    })
                    .position(x: size.width / 2, y: max(80, size.height - 56))
                    .onDisappear { if model.confirm == nil { model.pillRect = nil } }
            }
            // Human confirmation pill is NEVER gated by `showBuddy` (`model.visible`), and stays clamped on screen.
            if (onThisScreen && model.visible && !model.voiceOnlyMinimal && !model.driveRealCursor) || (model.confirm != nil && (onThisScreen || isPrimary)) {
                let clampedX = min(max(190, center.x), max(190, size.width - 190))
                let clampedY = min(max(64, center.y + Theme.Buddy.pillGap + 15), max(64, size.height - 52))
                PillContent(model: model, time: pose.time)
                    .background(GeometryReader { g in
                        Color.clear.preference(key: PillFrameKey.self, value: g.frame(in: .named("overlay")))
                    })
                    .frame(width: 600, height: 60)
                    .position(x: clampedX, y: clampedY)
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

/// Minimal Skydive-style floating caption & 1-click Stop bar.
/// Shows real-time transcript, action step, or final summary cleanly without voice chatter.
struct SkydiveCaptionBar: View {
    @ObservedObject var model: BuddyModel
    let time: Double

    private var activeCaption: String {
        if let b = model.bubble, !b.text.isEmpty {
            let n = b.visible(at: time)
            return String(b.text.prefix(max(1, n)))
        }
        switch model.state {
        case .listening: return "正在聆听… 说完自动执行"
        case .thinking: return "正在思考…"
        case .working:
            let raw = model.labelText.trimmingCharacters(in: .whitespacesAndNewlines)
            return (raw.isEmpty || raw == "Working") ? "正在操作…" : raw
        case .done: return "已完成"
        case .error:
            let raw = model.labelText.trimmingCharacters(in: .whitespacesAndNewlines)
            return (raw.isEmpty || raw == "Error") ? "执行受阻" : raw
        case .paused: return "已暂停"
        case .waiting: return "等待确认"
        case .idle: return ""
        }
    }

    private var isBusy: Bool {
        model.state == .listening || model.state == .thinking || model.state == .working
    }

    private var dotColor: Color {
        switch model.state {
        case .error: return Theme.Palette.cutaway
        case .done: return Theme.Palette.landed
        case .waiting: return Theme.Palette.hold
        default: return VivicBrandStyle.sky
        }
    }

    var body: some View {
        let text = activeCaption
        if !text.isEmpty {
            HStack(spacing: 10) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                Text(text)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.primary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 420, alignment: .leading)
                if isBusy {
                    Button {
                        model.onStop?()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 9, weight: .bold))
                            Text("停止")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Theme.Palette.cutaway))
                    }
                    .buttonStyle(.plain)
                    .help("停止当前任务（或连按两下 Esc）")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 0.6))
            .shadow(color: Color.black.opacity(0.16), radius: 14, y: 6)
            .opacity(model.bubble?.opacity(at: time) ?? 1.0)
            .animation(Theme.Motion.snappy, value: model.state)
        }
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

    /// Let the model see Freefall: include the overlay in screen capture.
    public func setVisibleToCapture(_ on: Bool) {
        visibleToCapture = on
        panels.forEach { $0.sharingType = on ? .readOnly : .none }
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
            p.sharingType = visibleToCapture ? .readOnly : .none
            let b = CGDisplayBounds(id)
            let host = NSHostingView(rootView: OverlayRootView(model: model, origin: b.origin, size: b.size))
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
        let cloud = model.cloudRect?.insetBy(dx: -6, dy: -6)
        let hitRects = [pill, cloud].compactMap { $0 }
        // Interactive regions take clicks once the pointer reaches them.
        OwnWindows.setTakingClicks(hitRects)
        let overHit = hitRects.contains { $0.contains(pointer) }
        for p in panels where p.ignoresMouseEvents == overHit {
            p.ignoresMouseEvents = !overHit
        }
    }
}
