import AppKit
import Combine
import FreefallCore
import QuartzCore
import SwiftUI

/// State of the companion and everything around it (label pill, bubble,
/// confirmation pill, ink). Positions are Quartz global points. Advanced at
/// 60 Hz by `OverlayController`; views read `pose` and the published fields.
public final class BuddyModel: ObservableObject {
    public struct Pose: Equatable {
        public var tip: CGPoint = .zero
        public var tilt: Double = 0
        public var scale: Double = 1
        public var breath: Double = 0  // 0...1
        public var trail: [TrailDot] = []
        public var shake: CGFloat = 0
        public var time: Double = 0
    }

    public struct TrailDot: Equatable, Identifiable {
        public var id: Int
        public var point: CGPoint
        public var size: CGFloat
        public var alpha: Double
    }

    public struct Bubble: Equatable {
        public enum Style: Equatable { case transcript, say }
        public var text: String
        public var style: Style
        public var start: Double
        /// Characters visible at `time` (type-on 22 ms per char, capped 0.9 s).
        public func visible(at time: Double) -> Int {
            guard style == .say else { return text.count }
            let per = min(0.022, 0.9 / Double(max(1, text.count)))
            return min(text.count, max(0, Int((time - start) / per)))
        }
        public func expired(at time: Double) -> Bool {
            guard style == .say else { return false }
            let typed = min(0.9, 0.022 * Double(text.count))
            let words = Double(text.split(separator: " ").count)
            return time > start + typed + 3 + 0.04 * words + Theme.Duration.slow
        }
        public func opacity(at time: Double) -> Double {
            guard style == .say else { return 1 }
            let typed = min(0.9, 0.022 * Double(text.count))
            let words = Double(text.split(separator: " ").count)
            let fadeStart = start + typed + 3 + 0.04 * words
            return time < fadeStart ? 1 : max(0, 1 - (time - fadeStart) / Theme.Duration.slow)
        }
    }

    public struct Confirm: Equatable {
        public var id: String
        public var summary: String
        public var total: Double
        public var start: Double
        public var pausedFor: Double = 0
        public var hoverStart: Double?
        public func remaining(at time: Double) -> Double {
            let paused = pausedFor + (hoverStart.map { time - $0 } ?? 0)
            return max(0, total - (time - start - paused))
        }
    }

    /// A drawing on the overlay. Shapes: circle, rect (inspect), highlight,
    /// arrow (from `rect.origin` to `end`), label (a bubble next to `rect`),
    /// text. Fades out over its last `fade` seconds.
    public struct Ink: Identifiable, Equatable {
        public var id = UUID()
        public var shape: String
        public var rect: CGRect  // global points
        public var color: Color
        public var until: Double
        public var text: String?
        /// Arrow head, global points.
        public var end: CGPoint?
        /// Draw only inside these rects (the target app's windows, global
        /// points); nil draws anywhere.
        public var clip: [CGRect]?
        public var fade: Double = 0.8

        public func opacity(at t: Double) -> Double {
            guard fade > 0 else { return t < until ? 1 : 0 }
            return max(0, min(1, (until - t) / fade))
        }
    }

    /// How long Guide ink and points stay up (seconds), fading at the end.
    public static let guideInkSeconds = 6.0

    @Published public var state: BuddyState = .idle
    @Published public var labelText: String = ""
    @Published public private(set) var pose = Pose()
    @Published public var bubble: Bubble?
    @Published public var confirm: Confirm?
    @Published public var micLevel: Double = 0
    @Published public var speakerLevel: Double = 0
    @Published public var auraPhase: AuraPhase = .idle
    @Published public var auraIntensity: Double = 0.0
    @Published public var auraSetting: AuraIntensity = .standard
    /// Global Quartz point of the active target, drives directional screen-edge flare & hand-drawn circle.
    @Published public var auraFocus: CGPoint?
    /// Short handwritten note beside the hand-drawn target circle (e.g. "点这里发出去").
    @Published public var targetNote: String?
    /// Bare handwritten margin task notes (zero boxes, zero buttons).
    @Published public var marginTasks: [MarginTaskSketch] = []
    /// Voice-first minimal mode (Sky/Skydive style): clean floating caption pill + whisper glow + bare notes.
    @Published public var voiceOnlyMinimal: Bool = true
    /// Drive mode uses the real macOS system cursor gliding smoothly along a minimum-jerk arc;
    /// hide the competing separate virtual arrow cursor so there is never a double-cursor on screen.
    @Published public var driveRealCursor: Bool = false
    /// Recent real-cursor trail points sampled at 60 Hz while a Drive glide is in progress.
    @Published public var driveTrail: [CGPoint] = []
    /// Single-line transient status/transcript/error text anchored beneath the top Vivic Cloud.
    @Published public var cloudStatus: String = ""
    /// True while the pointer hovers over the top Vivic Cloud (shows stop glyph when busy).
    @Published public var cloudHovering: Bool = false
    @Published public var ink: [Ink] = []
    @Published public var visible = true
    @Published public private(set) var burstStart: Double?
    @Published public private(set) var ripple: (point: CGPoint, time: Double)? {
        didSet {}
    }

    public var followPointer = false
    /// Global frame of the visible pill (for click routing), set by the view.
    public var pillRect: CGRect?
    /// Global frame of the clickable top Vivic cloud, set by the view.
    public var cloudRect: CGRect?
    public var onStop: (() -> Void)?
    public var onConfirm: ((String, Bool) -> Void)?
    public var onCloudTap: (() -> Void)?

    var flight: Flight?
    var landing: [(Double, () -> Void)] = []
    var velocity = CGPoint.zero
    var lastAdvance: Double = 0
    var lastStateChange: Double = 0
    var errorStart: Double?
    var stateReset: Double?
    var rawLevel: Double = 0
    var rawSpeakerLevel: Double = 0
    var auraOverrideUntil: Double = 0
    var driveGlideUntil: Double = 0
    var cloudStatusUntil: Double?

    /// Calm upper-right parking spot on the primary display when idle (never stalks the user's pointer).
    public static var homePosition: CGPoint {
        let b = CGDisplayBounds(CGMainDisplayID())
        guard b.width > 120, b.height > 120 else { return CGPoint(x: 1180, y: 64) }
        return CGPoint(x: b.maxX - 54, y: b.minY + 64)
    }

    public init() {
        pose.tip = Self.homePosition
    }

    public static var now: Double { CACurrentMediaTime() }

    // MARK: - Commands from the session

    public func setLabel(_ label: String, detail: String? = nil) {
        let s = BuddyState(label: label)
        set(state: s, text: s == .working ? String((detail ?? label).prefix(28)) : (s == .idle ? "" : label))
    }

    public func set(state s: BuddyState, text: String? = nil) {
        let changed = s != state
        state = s
        labelText = text ?? s.word
        if changed {
            lastStateChange = Self.now
            Announcer.shared.announce("Freefall is \(labelText.isEmpty ? "idle" : labelText)")
        }
        errorStart = s == .error ? Self.now : nil
        if s == .done { burstStart = Self.now }
        stateReset = (s == .error || s == .done) ? Self.now + 4 : nil
        if Self.now >= auraOverrideUntil {
            syncAuraToState(s)
        }
        if s != .waiting, let c = confirm {
            // Never drop a pending confirmation silently: the brain is blocked
            // on the reply. Leaving the waiting state answers no.
            confirm = nil
            cancelPreview()  // the previewed line will not run
            onConfirm?(c.id, false)
        }
    }

    public func showError(_ text: String) {
        let short = String(text.prefix(48))
        set(state: .error, text: String(text.prefix(40)))
        setCloudStatus(short, duration: 0)
    }

    /// Show a delicate pearlescent click ripple at a real-cursor Drive click target.
    public func showClickRipple(at point: CGPoint) {
        ripple = (point, Self.now)
    }

    /// Mark an active real-cursor Drive glide so the 60 Hz overlay loop samples a tapered trail
    /// directly from `Displays.pointer` without per-step cross-thread dispatch.
    public func beginDriveGlide(duration: Double) {
        let now = Self.now
        driveGlideUntil = max(driveGlideUntil, now + max(0.05, duration))
    }

    /// Set the transient single-line status/transcript under the top cloud (`duration == 0` keeps it until replaced/cleared).
    public func setCloudStatus(_ text: String, duration: Double = 2.5) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = clean.lowercased()
        let hiddenGeneric = ["idle", "listening", "thinking", "working", "done", "paused", "waiting", "acting", "speaking"]
        if clean.isEmpty || hiddenGeneric.contains(lower) {
            cloudStatus = ""
            cloudStatusUntil = nil
            return
        }
        cloudStatus = String(clean.prefix(64))
        if duration <= 0 {
            cloudStatusUntil = nil
        } else {
            cloudStatusUntil = Self.now + duration
        }
    }

    public func say(_ text: String) {
        bubble = Bubble(text: text, style: .say, start: Self.now)
        setCloudStatus(text, duration: 2.5)
    }
    public func transcript(_ text: String) {
        bubble = Bubble(text: text, style: .transcript, start: Self.now)
        setCloudStatus(text, duration: 2.5)
    }

    public func requestConfirm(id: String, summary: String, countdown: Double) {
        confirm = Confirm(id: id, summary: summary, total: max(1, countdown), start: Self.now)
        set(state: .waiting, text: "Waiting for you")
        Announcer.shared.announce("Freefall wants to \(summary.lowercased()) in \(Int(countdown)) seconds", high: true)
    }

    public func answerConfirm(_ approved: Bool) {
        guard let c = confirm else { return }
        confirm = nil
        if !approved { cancelPreview() }  // declined or timed out: the previewed line will not run
        onConfirm?(c.id, approved)
        set(state: approved ? .working : .idle)
    }

    public func hoverConfirm(_ inside: Bool) {
        guard var c = confirm else { return }
        let t = Self.now
        if inside, c.hoverStart == nil { c.hoverStart = t }
        if !inside, let h = c.hoverStart { c.pausedFor += t - h; c.hoverStart = nil }
        confirm = c
    }

    public func setMicLevel(_ level: Double) { rawLevel = min(1, max(0, level)) }
    public func setSpeakerLevel(_ level: Double) { rawSpeakerLevel = min(1, max(0, level)) }

    public func setAura(phase: AuraPhase, intensity: Double = 0.72, focus: CGPoint? = nil, holdSeconds: Double = 1.6) {
        auraPhase = phase
        auraIntensity = min(1, max(0, intensity))
        if let focus { auraFocus = focus }
        if phase == .idle {
            auraFocus = nil
            auraOverrideUntil = 0
        } else {
            auraOverrideUntil = Self.now + holdSeconds
        }
    }

    private func syncAuraToState(_ s: BuddyState) {
        switch s {
        case .idle, .paused, .done:
            auraPhase = .idle
            auraIntensity = 0
            auraFocus = nil
        case .listening:
            auraPhase = .listening
            auraIntensity = 0.55
        case .thinking:
            auraPhase = .thinking
            auraIntensity = 0.72
        case .working:
            auraPhase = .acting
            auraIntensity = 0.88
        case .waiting:
            auraPhase = .waiting
            auraIntensity = 0.78
        case .error:
            auraPhase = .error
            auraIntensity = 0.80
        }
    }

    public func draw(_ i: Ink) {
        ink.append(i)
        if ink.count > 24 { ink.removeFirst(ink.count - 24) }
    }

    /// `clear`, and Esc: every drawing goes at once.
    public func clearInk() {
        if !ink.isEmpty { ink.removeAll() }
        holdUntil = nil
        tracePath = nil
    }

    /// While set and in the future, the companion stays where it landed
    /// instead of following the pointer (a Guide point).
    public private(set) var holdUntil: Double?

    /// Guide: fly to a target and stay there for `hold` seconds. The user's
    /// real pointer never moves: only the overlay does.
    public func point(to target: CGPoint, hold: Double = BuddyModel.guideInkSeconds) {
        fly(to: target)
        holdUntil = Self.now + hold + (flight?.duration ?? 0)
    }

    /// The current flight (or where it parked) is a gate preview: nothing was
    /// clicked, so it lands with no ripple and `cancelPreview` takes it back.
    public private(set) var previewing = false
    /// Whether the current flight ends with a click ripple.
    var flightRipples = true

    /// The gate is deciding a line that acts at `target`: fly there now, as
    /// feedback only. No ripple on landing; the line itself, if it comes,
    /// flies again with the normal `fly(to:)`.
    public func preview(to target: CGPoint) {
        fly(to: target)
        flightRipples = false
        previewing = true
    }

    /// The previewed line will not run (blocked, declined, timed out, stopped,
    /// or dropped by the brain): end the flight and go back to the pointer,
    /// instead of staying parked on a target nothing acts on. No ripple.
    public func cancelPreview(pointer: CGPoint = Displays.pointer) {
        guard previewing else { return }
        previewing = false
        holdUntil = nil
        landing.removeAll()
        let home = followPointer
            ? CGPoint(x: pointer.x + Theme.Buddy.restOffset.width, y: pointer.y + Theme.Buddy.restOffset.height)
            : Self.homePosition
        var p = pose
        p.trail = []
        p.tilt = 0
        p.scale = 1
        if Theme.Motion.reduce {
            p.tip = home
            flight = nil
        } else {
            flight = Flight.plan(from: p.tip, to: home, at: Self.now)
        }
        pose = p
        flightRipples = false
    }

    /// Halt any in-flight cursor movement and discard pending landing callbacks (no phantom post-stop click ripple).
    public func cancelFlight() {
        previewing = false
        flight = nil
        landing.removeAll()
        flightRipples = false
        holdUntil = nil
        var p = pose
        p.trail = []
        p.tilt = 0
        p.scale = 1
        pose = p
    }

    /// Fly the tip to a global point; `then` runs 50 ms after landing (the click).
    public func fly(to target: CGPoint, then: (() -> Void)? = nil) {
        let t = Self.now
        holdUntil = nil
        previewing = false
        flightRipples = true
        setAura(phase: .acting, intensity: 0.85, focus: target, holdSeconds: 0.85)
        if Theme.Motion.reduce {
            pose.tip = target
            flight = nil
            if let then { landing.append((t + 0.15, then)) }
            return
        }
        flight = Flight.plan(from: pose.tip, to: target, at: t)
        if let then, let f = flight { landing.append((f.startTime + f.duration + 0.05, then)) }
    }

    /// Ink: fly to the start of `points`, then move along them for `duration`
    /// seconds, like a hand holding the pen. Returns when the ink starts
    /// (seconds from now). Reduce Motion: no flight, no trace, 0.
    @discardableResult
    public func trace(_ points: [CGPoint], duration: Double) -> Double {
        guard let first = points.first, !Theme.Motion.reduce else { return 0 }
        fly(to: first)
        let t = Self.now
        let begin = (flight.map { $0.startTime + $0.duration } ?? t) + 0.05
        tracePath = (points, begin, duration)
        holdUntil = begin + duration + 1.5
        return begin - t
    }

    var tracePath: (points: [CGPoint], start: Double, duration: Double)?

    /// Async variant for the executor: returns once the Drop has landed.
    public func flyAndLand(to target: CGPoint) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { self.fly(to: target) { c.resume() } }
        }
    }

    public func clickRipple(at p: CGPoint) { ripple = (p, Self.now) }

    // MARK: - Frame step

    public func advance(pointer: CGPoint, now t: Double = BuddyModel.now) {
        let dt = lastAdvance == 0 ? 1.0 / 60 : min(0.05, t - lastAdvance)
        lastAdvance = t
        var p = pose
        p.time = t
        // mic & speaker levels: 40 ms attack, 180 ms release
        let tau = rawLevel > micLevel ? 0.04 : 0.18
        let lv = micLevel + (rawLevel - micLevel) * (1 - exp(-dt / tau))
        if abs(lv - micLevel) > 0.002 { micLevel = lv }
        let sTau = rawSpeakerLevel > speakerLevel ? 0.035 : 0.16
        let slv = speakerLevel + (rawSpeakerLevel - speakerLevel) * (1 - exp(-dt / sTau))
        if abs(slv - speakerLevel) > 0.002 { speakerLevel = slv }
        if auraPhase == .interrupted && t > auraOverrideUntil {
            syncAuraToState(state)
        }

        if let tr = tracePath, t >= tr.start, flight.map({ $0.finished(at: t) }) ?? true {
            flight = nil  // landed on the pen's start
            let done = t >= tr.start + tr.duration
            p.tip = (done ? tr.points.last : Polyline.point(tr.points, at: (t - tr.start) / max(tr.duration, 0.01))) ?? p.tip
            p.trail = []
            p.tilt = 0
            p.scale = 1
            if done { tracePath = nil }
        } else if let f = flight {
            let pz = f.pose(at: t)
            p.tip = pz.point
            p.tilt = pz.tilt
            p.scale = pz.scale
            p.trail = f.trail(at: t).enumerated().map { TrailDot(id: $0.offset, point: $0.element.0, size: $0.element.1, alpha: $0.element.2) }
            if f.finished(at: t) {
                flight = nil
                p.trail = []
                p.tilt = 0
                p.scale = 1
                if flightRipples { clickRipple(at: f.end) }
            }
        } else if followPointer && state != .working && state != .waiting && !(holdUntil.map { t < $0 } ?? false) {
            // Critically-damped-ish spring toward pointer + rest offset.
            let target = CGPoint(x: pointer.x + Theme.Buddy.restOffset.width, y: pointer.y + Theme.Buddy.restOffset.height)
            let k = 120.0, damp = 2 * sqrt(k) * 0.72
            let ax = k * (target.x - p.tip.x) - damp * velocity.x
            let ay = k * (target.y - p.tip.y) - damp * velocity.y
            velocity = CGPoint(x: velocity.x + ax * dt, y: velocity.y + ay * dt)
            p.tip = CGPoint(x: p.tip.x + velocity.x * dt, y: p.tip.y + velocity.y * dt)
            p.trail = []
        }
        // landing callbacks
        if !landing.isEmpty {
            let due = landing.filter { $0.0 <= t }
            landing.removeAll { $0.0 <= t }
            due.forEach { $0.1() }
        }
        // idle breathing 2 s after the last state change
        if !Theme.Motion.reduce, flight == nil, t - lastStateChange > 2 {
            p.breath = (1 - cos(2 * .pi * (t - lastStateChange - 2) / Theme.Buddy.breathPeriod)) / 2
        } else {
            p.breath = 0
        }
        // error shake: 3 cycles, 6 pt, 0.4 s
        if let e = errorStart, t - e < 0.4, !Theme.Motion.reduce {
            p.shake = 6 * sin((t - e) / 0.4 * 3 * 2 * .pi) * (1 - (t - e) / 0.4)
        } else {
            p.shake = 0
        }
        if let r = stateReset, t > r { stateReset = nil; set(state: .idle, text: "") }
        if let b = bubble, b.expired(at: t) { bubble = nil }
        if ink.contains(where: { $0.until < t }) { ink.removeAll { $0.until < t } }
        if let h = holdUntil, t >= h { holdUntil = nil; velocity = .zero }
        if let r = ripple, t - r.time > 0.55 { ripple = nil }
        if let b = burstStart, t - b > 0.7 { burstStart = nil }
        if let until = cloudStatusUntil, t >= until {
            cloudStatusUntil = nil
            if state != .error { cloudStatus = "" }
        }
        if driveRealCursor && !Theme.Motion.reduce && t <= driveGlideUntil {
            if let last = driveTrail.last {
                if hypot(pointer.x - last.x, pointer.y - last.y) >= 1.5 {
                    driveTrail.append(pointer)
                    if driveTrail.count > 8 { driveTrail.removeFirst(driveTrail.count - 8) }
                }
            } else {
                driveTrail = [pointer]
            }
        } else if !driveTrail.isEmpty && t > driveGlideUntil + 0.14 {
            driveTrail.removeAll()
        }
        pose = p
        if let c = confirm, c.remaining(at: t) <= 0 { answerConfirm(false) }  // time-out means no
    }
}

/// VoiceOver announcements, throttled to one per 1.5 s (high priority skips the throttle).
public final class Announcer {
    public static let shared = Announcer()
    var last: Double = 0
    public func announce(_ text: String, high: Bool = false) {
        let t = CACurrentMediaTime()
        guard high || t - last > 1.5 else { return }
        last = t
        let priority: NSAccessibilityPriorityLevel = high ? .high : .medium
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: priority.rawValue])
    }
}
