import AppKit
import ApplicationServices
import Foundation
import FreefallCore

/// What happened when one command ran.
public struct ExecOutcome: Sendable {
    public var ok: Bool
    public var error: String?
    /// How it was done: "ax-press", "ax-focus", "ax-insert", "ax-value", "ax-confirm", "pid-events",
    /// "hid-events", "dry-run", "virtual", "noop".
    public var via: String
    /// Session-clock time when the OS event (or AX call) was issued.
    public var postedAt: Double?
    /// AX read-back and other facts for `computer.command.results.observed`.
    public var observed: [String: String]
    /// The OS events this command maps to (always filled, also in dry-run).
    public var planned: [OSEvent]
    /// Global point the companion should fly to, if any.
    public var cursor: CGPoint?
    /// For the user only (client log, pill), never sent to the brain: may
    /// name other apps, e.g. "Blocked by Slack".
    public var localNote: String?
    /// `point #N`: the element's frame now (global points), for the overlay.
    /// Local only, never sent.
    public var area: CGRect?

    public init(ok: Bool, error: String? = nil, via: String, postedAt: Double? = nil, observed: [String: String] = [:],
                planned: [OSEvent] = [], cursor: CGPoint? = nil)
    {
        self.ok = ok
        self.error = error
        self.via = via
        self.postedAt = postedAt
        self.observed = observed
        self.planned = planned
        self.cursor = cursor
    }

    public var observedJSON: JSONValue {
        var o: [String: JSONValue] = ["via": .string(via)]
        for (k, v) in observed { o[k] = .string(v) }
        return .object(o)
    }
}

/// Runs parsed commands in one of three modes.
///
/// * dry-run: plans OS events, posts nothing.
/// * background: AX first (press, focus, insert text, confirm), else
///   `CGEventPostToPid` to the target app; the real pointer never moves.
/// * drive: real `CGEventPost` to the HID stream (moves the pointer).
///
/// Tracks held keys and buttons and releases them on stop, NACK or crash.
/// Every posted event carries `Freefall.eventTag`.
public final class Executor {
    public var mode: InputMode
    /// App name or bundle id to aim background input at; nil = the app under the point.
    public var targetApp: String?
    public let poster: EventPoster
    public let clock: SessionClock
    public private(set) var held = HeldState()
    /// Where the last posted pointer event went, and where the held mouse
    /// button went down (global points). A stop lets go there, not over
    /// whatever the pointer was dragged onto.
    var lastPoint: CGPoint?
    public private(set) var pressedAt: CGPoint?
    /// Our own pid, never targeted.
    let ownPID = ProcessInfo.processInfo.processIdentifier
    /// Where the last pid-targeted command went (keyboard follows the last click).
    public private(set) var lastPID: pid_t?
    /// Background mode tries AX before events. Off = always CGEventPostToPid.
    public var preferAX = true
    /// OS events actually posted (not planned), for proofs and tests.
    public private(set) var postedCount = 0
    /// Element focused by the last background click, used by `type`.
    var lastFocused: AXNode?
    /// Only the next command can use a verified background Cmd+A.
    private(set) var selectedAll: SelectedAll?
    /// Drive mode with a target app refuses clicks that would land on another
    /// app's window. Sessions set this from the capture mode: on in Private
    /// mode, off when the whole screen is shared (the agent may act on any window).
    public var restrictClicksToTarget = true
    /// Drive mode with a target app: every on-screen window that can take the
    /// click now, front to back, marked when the target owns it; nil when the
    /// target is not running. Replaceable in tests.
    public lazy var windowStack: () -> [StackedWindow]? = { [unowned self] in
        guard let name = self.targetApp, let pid = Apps.find(name)?.processIdentifier else { return nil }
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let own = OwnWindows.snapshot()
        return Self.clickStack(info, target: pid, own: self.ownPID, ownClickThrough: own.clickThrough, ownTakingClicks: own.takingClicks)
    }

    /// The windows a HID click can land on, front to back, from
    /// CGWindowListCopyWindowInfo rows (already front to back, all layers):
    /// floating panels, banners, the Dock, menus and popovers count like any
    /// window, so another app's on top of the target blocks the point. Rows
    /// with alpha 0 are dropped. Freefall's own windows are dropped only when
    /// they ignore mouse events (`ownClickThrough`, by window number), and
    /// the parts of those that still take clicks (`ownTakingClicks`, Quartz
    /// global points) go on top as blocking.
    static func clickStack(_ info: [[String: Any]], target pid: pid_t, own: pid_t,
                           ownClickThrough: Set<Int>, ownTakingClicks: [CGRect]) -> [StackedWindow] {
        var out = ownTakingClicks.map {
            StackedWindow(x: Double($0.minX), y: Double($0.minY), w: Double($0.width), h: Double($0.height), isTarget: false, owner: "Freefall")
        }
        for w in info {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            if let a = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, a <= 0 { continue }
            let owner = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
            if owner == own, let n = (w[kCGWindowNumber as String] as? NSNumber)?.intValue, ownClickThrough.contains(n) { continue }
            let bw = Double(b["Width"] ?? 0), bh = Double(b["Height"] ?? 0)
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let winName = w[kCGWindowName as String] as? String
            let ownerName = w[kCGWindowOwnerName as String] as? String
            // macOS Sequoia/Tahoe hosts the Dock inside a full-display transparent layer-20 container
            // named "Dock" (localized owner "程序坞"/"Dock") and draws the OS cursor as a Window Server
            // "Cursor" window; skip the fullscreen transparent container and add back the actual visible
            // Dock bar strip so real Dock icons remain protected from stray clicks.
            if layer == 20, winName == "Dock", (ownerName == "Dock" || ownerName == "程序坞"), bw >= 600, bh >= 400 {
                if let dockBar = Self.visibleDockStrip(in: CGRect(x: Double(b["X"] ?? 0), y: Double(b["Y"] ?? 0), width: bw, height: bh)) {
                    out.append(StackedWindow(x: Double(dockBar.minX), y: Double(dockBar.minY),
                                             w: Double(dockBar.width), h: Double(dockBar.height),
                                             isTarget: false, owner: ownerName))
                }
                continue
            }
            if ownerName == "Window Server", winName == "Cursor" { continue }
            out.append(StackedWindow(x: Double(b["X"] ?? 0), y: Double(b["Y"] ?? 0), w: bw, h: bh,
                                     isTarget: owner == pid && owner != own, owner: ownerName))
        }
        return out
    }

    /// Computes the real visible Dock bar rect in Quartz coordinates (origin top-left) from NSScreen visibleFrame,
    /// returning nil when the Dock is auto-hidden (zero reserved strip).
    static func visibleDockStrip(in displayQuartzRect: CGRect) -> CGRect? {
        guard Thread.isMainThread || !NSScreen.screens.isEmpty else { return nil }
        guard let mainH = NSScreen.screens.first?.frame.height else { return nil }
        for screen in NSScreen.screens {
            let f = screen.frame
            let q = CGRect(x: f.minX, y: mainH - f.maxY, width: f.width, height: f.height)
            guard abs(q.minX - displayQuartzRect.minX) < 4 && abs(q.minY - displayQuartzRect.minY) < 4 else { continue }
            let vf = screen.visibleFrame
            let bottomH = vf.minY - f.minY
            if bottomH > 4 {
                return CGRect(x: q.minX, y: q.maxY - bottomH, width: q.width, height: bottomH)
            }
            let leftW = vf.minX - f.minX
            if leftW > 4 {
                return CGRect(x: q.minX, y: q.minY, width: leftW, height: q.height)
            }
            let rightW = f.maxX - vf.maxX
            if rightW > 4 {
                return CGRect(x: q.maxX - rightW, y: q.minY, width: rightW, height: q.height)
            }
        }
        return nil
    }
    /// The `off_target_window` error line for the brain, plus a note for the
    /// user only. Another app's name never goes to the brain or a model: the
    /// error says just "blocked by another app's window", and the owner's name
    /// (kCGWindowOwnerName; "Window Server" for the menu bar) goes into the
    /// local note for the client log and the pill.
    static func offTarget(app: String, blocker: StackedWindow?) -> (error: String, localNote: String?) {
        guard let blocker else {
            return ("off_target_window: that point is not on a visible part of \(app)'s windows (a gap or the border "
                + "around them); aim inside a visible part of the app", nil)
        }
        let name = blocker.owner.flatMap { $0.isEmpty ? nil : $0 }
        return ("off_target_window: blocked by another app's window", name.map { "Blocked by \($0)" } ?? "Blocked by another window")
    }

    /// The real pointer (Quartz points), where a press without a point lands.
    public var pointerLocation: () -> (x: Double, y: Double) = {
        let p = CGEvent(source: nil)?.location ?? .zero
        return (Double(p.x), Double(p.y))
    }

    /// The frontmost app's pid: where drive-mode key events land.
    public var frontmostPID: () -> pid_t? = { Apps.frontmost?.processIdentifier }
    /// Full-screen Drive mode: allow `#N` element execution against the current frontmost app
    /// (verified strictly against frontmost pid + live snapshot so switching apps never clicks wrong windows).
    public var allowFrontmostElements = false
    /// When true in Drive mode, smoothly glides the real macOS system cursor along a
    /// minimum-jerk curved arc (Skydive / OpenDive feel) instead of teleporting in 1 frame.
    /// Off by default so unit tests asserting exact planned OSEvent sequences stay deterministic.
    public var smoothDriveGlide = false
    /// Checked on every step of a smooth Drive glide and right before posting any OS event
    /// (especially mouseDown) so user takeover aborts atomically before clicking.
    public var shouldAbort: () -> Bool = { false }
    /// Called on the executor queue whenever Drive finishes a pointer glide/click at a global point.
    public var onDrivePointer: ((CGPoint, Bool) -> Void)?
    /// Called on the executor queue right as a smooth Drive glide starts, passing expected duration in seconds
    /// so the overlay can sample a tapered trail directly from the real pointer at 60 Hz.
    public var onDriveGlideStart: ((Double) -> Void)?
    /// Optional override for checking which PID owns the topmost visible window at a global point (for tests).
    public var topPIDAt: ((CGPoint) -> pid_t?)?
    /// Screen bounds lookup used to clamp intermediate curved-arc points inside display edges
    /// so smooth cursor glides never clip macOS Hot Corners, Dock edges, or fullscreen menu bars.
    public var screenBoundsAt: (CGPoint) -> CGRect? = { point in
        let rects = Displays.all().map { CGRect(x: $0.x, y: $0.y, width: $0.widthPt, height: $0.heightPt) }
        return rects.first(where: { $0.contains(point) }) ?? rects.first
    }
    /// How long drive mode waits for the target to come forward after a click.
    public var frontmostWait: Double = 0.5
    /// How long `axType` polls `AXValue` after an AX write returns success, so
    /// asynchronous AX trees (Chromium/Electron `contenteditable`) settle before
    /// falling back to key events (which would otherwise insert a duplicate copy).
    public var axTypeSettleTimeout: Double = 0.2
    var axTypeSleep: (useconds_t) -> Void = { usleep($0) }

    public init(mode: InputMode, targetApp: String? = nil, poster: EventPoster? = nil, clock: SessionClock = SessionClock()) {
        self.mode = mode
        self.targetApp = targetApp
        // Dry-run and Guide never get a poster that can reach the OS.
        self.poster = poster ?? (mode == .dryRun || mode == .guide ? RecordingPoster() : CGEventPoster())
        self.clock = clock
    }

    public var inputBackend: String {
        switch mode {
        case .dryRun, .guide: return "none"
        case .background: return "ax+pid"
        case .drive: return "cgevent"
        }
    }

    /// Guide mode's refusal, for every command that is not guide-safe.
    public static let guideRefusal = "guide_mode: Guide never acts; point, circle or say instead"

    // MARK: - Target resolution

    public func targetPID(at point: CGPoint?) -> pid_t? {
        if let name = targetApp {
            return Apps.find(name)?.processIdentifier
        }
        if let p = point, let pid = Apps.pidAt(p, excluding: [ownPID]) { return pid }
        if let last = lastPID { return last }
        if let f = Apps.frontmost?.processIdentifier, f != ownPID { return f }
        return nil
    }

    // MARK: - Execute

    public func execute(_ cmd: Command, mapping: Mapping?) -> ExecOutcome {
        let selection = selectedAll
        selectedAll = nil
        // Guide never acts: refused before planning, so nothing is posted or held.
        if mode == .guide && !cmd.isGuideSafe {
            return ExecOutcome(ok: false, error: Self.guideRefusal, via: "none")
        }
        if cmd.element != nil {  // only executeElement acts on table ids
            return ExecOutcome(ok: false, error: "bad_command: element commands need an element table", via: "none")
        }
        if case .open(let name) = cmd { return open(name) }
        // The picture travels with the wire command; the session calls copyPicture.
        if case .copyRegion = cmd { return copyPicture(nil) }
        var planHeld = held
        let planned: [OSEvent]
        do {
            planned = try EventPlanner.plan(cmd, mapping: mapping, held: &planHeld)
        } catch {
            return ExecOutcome(ok: false, error: "no_frame_mapping", via: "none")
        }
        let cursor: CGPoint? = cmd.point.flatMap { p in
            mapping.map { m in let g = m.toGlobal(Double(p.x), Double(p.y)); return CGPoint(x: g.x, y: g.y) }
        }
        if cmd.isShow {  // points and ink: the overlay draws them, in every mode
            return ExecOutcome(ok: true, via: "overlay", postedAt: clock.now(), cursor: cursor)
        }
        switch mode {
        case .guide:
            // Only guide-safe commands get here, and they plan no input
            // (a wait plans a sleep, which the session runs off this queue).
            return ExecOutcome(ok: true, via: "noop", postedAt: clock.now(), cursor: cursor)
        case .dryRun:
            held = planHeld
            for e in planned { try? poster.post(e, to: .system) }
            return ExecOutcome(ok: true, via: cmd.isMutating || cursor != nil ? "dry-run" : "noop", postedAt: clock.now(),
                               planned: planned, cursor: cursor)
        case .drive:
            // A release without a point (`release_mouse`) always goes through.
            if targetApp != nil, restrictClicksToTarget, planned.contains(where: { $0.kind == .mouseDown || $0.kind == .scroll || ($0.kind == .mouseUp && $0.x != nil) }) {
                // HID events land on the frontmost window under the point:
                // refuse any where that is not the target app's.
                guard let stack = windowStack() else {
                    return ExecOutcome(ok: false, error: "no_target_app", via: "none", planned: planned, cursor: cursor)
                }
                if let off = CaptureSource.offTarget(planned, stack: stack, pointer: pointerLocation()) {
                    let msg = Self.offTarget(app: targetApp ?? "the target app", blocker: off.blocker)
                    var out = ExecOutcome(ok: false, error: msg.error, via: "none", planned: planned, cursor: cursor)
                    out.localNote = msg.localNote
                    return out
                }
            }
            let t = clock.now()
            do {
                if smoothDriveGlide, let first = planned.first, first.kind == .mouseMove,
                   let tx = first.x, let ty = first.y {
                    let targetPt = CGPoint(x: tx, y: ty)
                    try glideSystemCursor(to: targetPt, flags: first.flags)
                }
                if shouldAbort() {
                    releaseAll()
                    return ExecOutcome(ok: false, error: "interrupted", via: "hid-events", planned: planned, cursor: cursor)
                }
                try postAll(planned, to: .system)
                if let cursor {
                    let clicked = planned.contains(where: { $0.kind == .mouseDown })
                    onDrivePointer?(cursor, clicked)
                }
            } catch is DriveAbort {
                return ExecOutcome(ok: false, error: "interrupted", via: "hid-events", planned: planned, cursor: cursor)
            } catch {
                return ExecOutcome(ok: false, error: "\(error)", via: "hid-events", planned: planned, cursor: cursor)
            }
            return ExecOutcome(ok: true, via: planned.isEmpty ? "noop" : "hid-events", postedAt: t, planned: planned, cursor: cursor)
        case .background:
            return background(cmd, planned: planned, planHeld: planHeld, cursor: cursor, selection: selection)
        }
    }

    private var lastGlideAt: Double = 0
    private var lastGlidePID: pid_t?

    /// Pure Fitts-inspired glide duration (seconds) so real-cursor motion is clearly visible at 30 fps
    /// without dragging out rapid sequences like typing on Calculator.
    public static func glideDuration(distance: Double, rapid: Bool = false, reduced: Bool = false) -> Double {
        if reduced { return 0.12 }
        let base = min(0.40, max(0.12, 0.10 + 0.075 * log2(1.0 + max(0.0, distance) / 40.0)))
        return rapid ? max(0.12, base * 0.70) : base
    }

    /// Pure minimum-jerk curved arc points from `start` to `end`, clamped `inset` points inside
    /// `bounds` on intermediate frames so glides never clip macOS Hot Corners or Dock edges.
    public static func minimumJerkArc(from start: CGPoint, to end: CGPoint, bounds: CGRect?,
                                      steps: Int, inset: CGFloat = 8, straight: Bool = false) -> [CGPoint] {
        let count = max(1, steps)
        let dx = end.x - start.x, dy = end.y - start.y
        let distance = hypot(dx, dy)
        guard distance > 1, count > 1 else { return [end] }
        let nx = -dy / distance, ny = dx / distance
        let bow = straight ? 0.0 : min(34.0, distance * 0.07)
        let safeRect: CGRect? = bounds.flatMap { b in
            let r = b.insetBy(dx: inset, dy: inset)
            return (r.width > 10 && r.height > 10) ? r : nil
        }
        var pts: [CGPoint] = []
        pts.reserveCapacity(count)
        for i in 1...count {
            if i == count {
                pts.append(end)
                continue
            }
            let u = Double(i) / Double(count)
            // Minimum-jerk polynomial: 0 velocity & 0 acceleration at both endpoints.
            let e = u * u * u * (10 - 15 * u + 6 * u * u)
            let arc = sin(.pi * e) * bow
            var px = start.x + dx * e + nx * arc
            var py = start.y + dy * e + ny * arc
            if let r = safeRect {
                px = min(max(r.minX, px), r.maxX)
                py = min(max(r.minY, py), r.maxY)
            }
            pts.append(CGPoint(x: px, y: py))
        }
        return pts
    }

    private enum DriveAbort: Error { case interrupted }

    private func glideSystemCursor(to target: CGPoint, flags: UInt64, pid: pid_t? = nil) throws {
        let cur = pointerLocation()
        let start = CGPoint(x: cur.x, y: cur.y)
        let distance = hypot(target.x - start.x, target.y - start.y)
        guard distance > 4 else { return }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let now = clock.now()
        let rapid = (now - lastGlideAt) < 0.40 && distance < 150.0 && (pid == nil || lastGlidePID == nil || pid == lastGlidePID)
        let duration = Self.glideDuration(distance: distance, rapid: rapid, reduced: reduced)
        let steps = max(6, min(36, Int((duration * 90.0).rounded())))
        let pts = Self.minimumJerkArc(from: start, to: target, bounds: screenBoundsAt(target), steps: steps, straight: reduced)
        let stepUs = steps > 1 ? useconds_t((duration / Double(steps)) * 1_000_000) : 0
        onDriveGlideStart?(duration + 0.06)
        for (idx, p) in pts.enumerated() {
            if shouldAbort() {
                throw DriveAbort.interrupted
            }
            try poster.post(OSEvent(.mouseMove, x: Double(p.x), y: Double(p.y), flags: flags), to: .system)
            postedCount += 1
            lastPoint = p
            if idx + 1 < pts.count && stepUs > 0 {
                usleep(stepUs)
            }
        }
        let settleUs: useconds_t = reduced ? 0 : (rapid ? 25_000 : 50_000)
        if settleUs > 0 {
            usleep(settleUs)
        }
        if shouldAbort() {
            throw DriveAbort.interrupted
        }
        lastGlideAt = clock.now()
        lastGlidePID = pid ?? lastGlidePID
    }

    func postAll(_ evs: [OSEvent], to target: PostTarget) throws {
        do {
            for e in evs {
                if shouldAbort() {
                    throw DriveAbort.interrupted
                }
                try poster.post(e, to: target)
                if e.kind != .sleep { postedCount += 1 }
                let at = e.x.flatMap { x in e.y.map { CGPoint(x: x, y: $0) } }
                // Track only events actually posted, including partial chords and drags.
                switch e.kind {
                case .keyDown:
                    if let key = e.key, !held.keys.contains(key) { held.keys.append(key) }
                case .keyUp: held.keys.removeAll { $0 == e.key }
                case .mouseDown:
                    held.button = e.button
                    pressedAt = at ?? lastPoint  // `hold mouse` goes down where the last move left the pointer
                case .mouseUp:
                    held.button = nil
                    pressedAt = nil
                default: break
                }
                if let at { lastPoint = at }
            }
        } catch {
            releaseAll()
            throw error
        }
    }

    func background(_ cmd: Command, planned: [OSEvent], planHeld: HeldState, cursor: CGPoint?, selection: SelectedAll?) -> ExecOutcome {
        func fail(_ why: String) -> ExecOutcome { ExecOutcome(ok: false, error: why, via: "none", planned: planned, cursor: cursor) }

        switch cmd {
        case .say, .done, .note, .taskAdd, .taskActivate, .taskDone:
            return ExecOutcome(ok: true, via: "noop", postedAt: clock.now(), planned: planned)
        case .wait(let ms):
            usleep(useconds_t(max(0, ms)) * 1000)
            return ExecOutcome(ok: true, via: "noop", postedAt: clock.now(), planned: planned)
        case .inspect:
            guard let p = cursor, let pid = targetPID(at: p) else { return fail("no_target_app") }
            let node = AXNode.application(pid: pid).element(at: p)
            return ExecOutcome(ok: true, via: "ax-read", postedAt: clock.now(), observed: node?.summary ?? [:], planned: planned, cursor: cursor)
        default:
            break
        }

        guard let pid = targetPID(at: cursor) else { return fail("no_target_app") }
        if !held.isEmpty && lastPID != pid {
            releaseAll()
            return fail("target_changed")
        }
        lastPID = pid
        if let selection, case .type(let text) = cmd {
            return replaceSelection(selection, text: text, pid: pid, requested: nil, planned: planned)
        }
        let app = AXNode.application(pid: pid)

        // AX first.
        switch preferAX ? cmd : .wait(ms: 0) {
        case .click(_, _, let button, let count) where button == .left && count == 1:
            if let p = cursor, let hit = app.elementOrDeepest(at: p) {
                if let out = axClick(hit, planned: planned, cursor: p) { return out }
            }
        case .type(let text):
            if let out = axType(text, app: app, planned: planned) { return out }
        case .press(let keys) where Self.isSelectAll(keys, held: planHeld):
            if let node = app.focused, node.pid == pid, node.isText, !node.isSecure {
                guard let process = ProcessIdentity.of(pid) else { return fail("stale_target") }
                return selectAll(field: AXTextField(node), pid: pid, planned: planned) { requested in
                    guard ProcessIdentity.stillBound(process, current: ProcessIdentity.of(pid)),
                          let focused = app.focused, focused.pid == pid, CFEqual(focused.element, node.element),
                          focused.isText, !focused.isSecure, focused.enabled else { return false }
                    return requested.map { CFEqual($0.element, focused.element) } ?? true
                }
            }
        case .press(let keys) where keys.count == 1:
            if let out = axPress(keys[0], app: app, planned: planned) { return out }
        default:
            break
        }

        // Fallback: events to the process; the real pointer stays put.
        let t = clock.now()
        do {
            try postAll(planned, to: .process(pid))
        } catch {
            return fail("\(error)")
        }
        var observed: [String: String] = ["pid": String(pid)]
        if let f = app.focused { observed.merge(f.summary.mapValues { $0 }, uniquingKeysWith: { a, _ in a }) }
        return ExecOutcome(ok: true, via: planned.isEmpty ? "noop" : "pid-events", postedAt: t, observed: observed, planned: planned, cursor: cursor)
    }

    /// Press a button-like element, or focus a text element.
    func axClick(_ hit: AXNode, planned: [OSEvent], cursor: CGPoint) -> ExecOutcome? {
        var node: AXNode? = hit
        for _ in 0..<4 {
            guard let n = node else { break }
            if n.isText {
                let t = clock.now()
                guard n.set(kAXFocusedAttribute, kCFBooleanTrue) else { return nil }
                lastFocused = n
                var obs = n.summary
                obs["focused"] = String(AXNode.application(pid: n.pid).focused.map { CFEqual($0.element, n.element) } ?? false)
                return ExecOutcome(ok: true, via: "ax-focus", postedAt: t, observed: obs, planned: planned, cursor: cursor)
            }
            if AXNode.pressRoles.contains(n.role), n.actions.contains(kAXPressAction) {
                let t = clock.now()
                guard n.perform(kAXPressAction) else { return nil }
                return ExecOutcome(ok: true, via: "ax-press", postedAt: t, observed: n.summary, planned: planned, cursor: cursor)
            }
            node = n.parent
        }
        return nil
    }

    /// Testable seam for `axType`: wraps the AX attributes of one focused text field.
    struct AXTextField {
        var isSecure: Bool
        var readValue: () -> String?
        var isSettable: (String) -> Bool
        var set: (String, String) -> Bool
        var summary: () -> [String: String]
        var readRange: () -> NSRange? = { nil }
        var setRange: (NSRange) -> Bool = { _ in false }

        init(_ node: AXNode) {
            isSecure = node.isSecure
            readValue = { node.value }
            isSettable = { node.isSettable($0) }
            set = { node.set($0, $1 as CFString) }
            summary = { node.summary }
            readRange = {
                guard let raw = node.attr(kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
                var r = CFRange()
                guard AXValueGetValue(raw as! AXValue, .cfRange, &r) else { return nil }
                return NSRange(location: r.location, length: r.length)
            }
            setRange = { range in
                var r = CFRange(location: range.location, length: range.length)
                guard let value = AXValueCreate(.cfRange, &r) else { return false }
                return node.set(kAXSelectedTextRangeAttribute, value)
            }
        }

        init(isSecure: Bool = false, readValue: @escaping () -> String?, isSettable: @escaping (String) -> Bool,
             set: @escaping (String, String) -> Bool, summary: @escaping () -> [String: String] = { ["role": "AXTextArea"] })
        {
            self.isSecure = isSecure
            self.readValue = readValue
            self.isSettable = isSettable
            self.set = set
            self.summary = summary
        }
    }

    struct SelectedAll {
        let pid: pid_t
        let field: AXTextField
        let matchesFocus: (AXNode?) -> Bool
        let range: NSRange
        let valueHash: Int  // detect edits without retaining the field's text
    }

    static func isSelectAll(_ keys: [String], held: HeldState) -> Bool {
        held.isEmpty && keys.count == 2 && keys.contains("a") && (keys.contains("cmd") || keys.contains("rightcmd"))
    }

    /// A background app can ignore posted shortcuts. Verify the selection
    /// in the field before acknowledging Cmd+A.
    func selectAll(field: AXTextField, pid: pid_t, planned: [OSEvent], matchesFocus: @escaping (AXNode?) -> Bool) -> ExecOutcome {
        selectedAll = nil
        let t = clock.now()
        guard !field.isSecure, matchesFocus(nil), let value = field.readValue() else {
            return ExecOutcome(ok: false, error: "stale_target", via: "none")
        }
        let range = NSRange(location: 0, length: value.utf16.count)
        guard field.isSettable(kAXSelectedTextRangeAttribute), field.setRange(range), field.readRange() == range else {
            return ExecOutcome(ok: false, error: "selection_unverified", via: "none")
        }
        selectedAll = SelectedAll(pid: pid, field: field, matchesFocus: matchesFocus, range: range, valueHash: value.hashValue)
        return ExecOutcome(ok: true, via: "ax-select-all", postedAt: t, planned: planned)
    }

    /// Refocusing can collapse the selection. Replace in place and check the
    /// whole result, even when the original text already matched.
    func replaceSelection(_ selection: SelectedAll, text: String, pid: pid_t, requested: AXNode?, planned: [OSEvent]) -> ExecOutcome {
        let field = selection.field
        guard mode == .background, preferAX, held.isEmpty, selection.pid == pid, selection.matchesFocus(requested),
              let value = field.readValue(), value.utf16.count == selection.range.length,
              value.hashValue == selection.valueHash, field.readRange() == selection.range else {
            return ExecOutcome(ok: false, error: "stale_target", via: "none")
        }
        let t = clock.now()
        let expected = Self.normalizeAXText(text)
        guard let attribute = [kAXSelectedTextAttribute, kAXValueAttribute].first(where: field.isSettable),
              field.set(attribute, text), waitForAXValue(field, matching: { Self.normalizeAXText($0) == expected }) != nil else {
            // An ambiguous write must never be retried as an append.
            return ExecOutcome(ok: false, error: "replacement_unverified", via: "none")
        }
        return ExecOutcome(ok: true, via: attribute == kAXSelectedTextAttribute ? "ax-insert" : "ax-value",
                           postedAt: t, observed: field.summary(), planned: planned)
    }

    static func normalizeAXText(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    static func occurrenceCount(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var start = haystack.startIndex
        while let range = haystack.range(of: needle, range: start..<haystack.endIndex) {
            count += 1
            start = range.upperBound
        }
        return count
    }

    /// True when `after` reflects inserting `text` into `before`, allowing
    /// editor normalization (e.g. Electron/Chromium `contenteditable` reporting
    /// `"\n"` when empty and `text + "\n"` after insert, or NBSP spaces).
    static func didAXInsert(_ text: String, before: String, after: String, requireCountIncrease: Bool) -> Bool {
        let normText = normalizeAXText(text)
        guard !normText.isEmpty else { return false }
        let normBefore = normalizeAXText(before)
        let normAfter = normalizeAXText(after)
        guard normAfter != normBefore, normAfter.contains(normText) else { return false }
        if requireCountIncrease && normBefore.contains(normText) {
            return occurrenceCount(of: normText, in: normAfter) > occurrenceCount(of: normText, in: normBefore)
        }
        return true
    }

    func waitForAXInsert(_ text: String, before: String, field: AXTextField, requireCountIncrease: Bool) -> String? {
        waitForAXValue(field) { Self.didAXInsert(text, before: before, after: $0, requireCountIncrease: requireCountIncrease) }
    }

    func waitForAXValue(_ field: AXTextField, matching accept: (String) -> Bool) -> String? {
        let stepUs: useconds_t = 10_000  // 10 ms
        let maxPolls = max(0, Int((axTypeSettleTimeout * 1000 / 10).rounded()))
        for attempt in 0...maxPolls {
            if let after = field.readValue(), accept(after) { return after }
            if attempt < maxPolls { axTypeSleep(stepUs) }
        }
        return nil
    }

    /// Insert text into the focused text element of the app.
    func axType(_ text: String, app: AXNode, planned: [OSEvent]) -> ExecOutcome? {
        let candidates = [app.focused, lastFocused].compactMap { $0 }.filter { $0.isText && $0.pid == app.pid }
        guard let node = candidates.first else { return nil }
        return axType(text, field: AXTextField(node), planned: planned)
    }

    func axType(_ text: String, field: AXTextField, planned: [OSEvent]) -> ExecOutcome? {
        guard !text.isEmpty else { return nil }
        let before = field.isSecure ? "" : (field.readValue() ?? "")
        let t = clock.now()
        // 1) Replace the selection (inserts at the caret, like typing).
        if field.isSettable(kAXSelectedTextAttribute), field.set(kAXSelectedTextAttribute, text) {
            if field.isSecure {
                return ExecOutcome(ok: true, via: "ax-insert", postedAt: t, observed: field.summary(), planned: planned)
            }
            if let after = waitForAXInsert(text, before: before, field: field, requireCountIncrease: false) {
                var obs = field.summary()
                obs["value"] = after
                return ExecOutcome(ok: true, via: "ax-insert", postedAt: t, observed: obs, planned: planned)
            }
        }
        // 2) Set the whole value. Empty Chromium/Electron `contenteditable`
        // fields report `"\n"` as their empty-block sentinel; drop it so we do
        // not prepend a stray leading newline/space before the dictated text.
        let nextValue = (before == "\n" || before == "\r\n") && !text.hasPrefix("\n") ? text : before + text
        if field.isSettable(kAXValueAttribute), field.set(kAXValueAttribute, nextValue) {
            if field.isSecure {
                return ExecOutcome(ok: true, via: "ax-value", postedAt: clock.now(), observed: field.summary(), planned: planned)
            }
            if let after = waitForAXInsert(text, before: before, field: field, requireCountIncrease: true) {
                var obs = field.summary()
                obs["value"] = after
                return ExecOutcome(ok: true, via: "ax-value", postedAt: clock.now(), observed: obs, planned: planned)
            }
        }
        return nil
    }

    /// Return confirms and Escape cancels the focused element when it supports it.
    func axPress(_ key: String, app: AXNode, planned: [OSEvent]) -> ExecOutcome? {
        guard let f = app.focused else { return nil }
        let action: String
        switch key {
        case "return": action = kAXConfirmAction
        case "escape": action = kAXCancelAction
        default: return nil
        }
        guard f.actions.contains(action) else { return nil }
        let t = clock.now()
        guard f.perform(action) else { return nil }
        return ExecOutcome(ok: true, via: "ax-confirm", postedAt: t, observed: f.summary, planned: planned)
    }

    // MARK: - open "name"

    /// Name -> app or folder on this Mac (OpenTarget), else a running app by
    /// name or bundle id. Replaceable in tests.
    public var resolveOpen: (String) -> OpenTarget? = { name in
        let fm = FileManager.default
        let isFolder: (String) -> Bool = { p in
            var dir: ObjCBool = false
            return fm.fileExists(atPath: p, isDirectory: &dir) && dir.boolValue && !NSWorkspace.shared.isFilePackage(atPath: p)
        }
        if let t = OpenTarget.resolve(name, home: fm.homeDirectoryForCurrentUser.path, isFolder: isFolder,
                                      list: { (try? fm.contentsOfDirectory(atPath: $0)) ?? [] }) {
            return t
        }
        if !name.hasPrefix("/"), !name.hasPrefix("~"), let url = Apps.find(name)?.bundleURL { return .app(path: url.path) }
        return nil
    }

    /// Opens the app (NSWorkspace) or the folder (in Finder). `activate`:
    /// bring it forward (drive); background opens without taking focus.
    /// Returns an error string or nil. Replaceable in tests.
    public var performOpen: (OpenTarget, Bool) -> String? = { target, activate in
        let ws = NSWorkspace.shared
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = activate
        let done = DispatchSemaphore(value: 0)
        var failed = false
        switch target {
        case .link(let url, let browser):
            if let browser {
                ws.open([url], withApplicationAt: browser, configuration: cfg) { _, e in
                    failed = e != nil
                    done.signal()
                }
            } else {
                ws.open(url, configuration: cfg) { _, e in
                    failed = e != nil
                    done.signal()
                }
            }
        case .app(let path):
            let appURL = URL(fileURLWithPath: path)
            let bundleName = appURL.lastPathComponent.lowercased()
            let running = ws.runningApplications.first { app in
                guard !app.isTerminated, let b = app.bundleURL else { return false }
                return b.standardizedFileURL == appURL.standardizedFileURL
                    || b.lastPathComponent.lowercased() == bundleName
            }
            let targetURL = running?.bundleURL ?? appURL
            if let running, activate {
                running.unhide()
                _ = running.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
                // If the running app already has a visible normal window on screen, activation
                // alone brings it forward in ~5ms (avoiding 5s LaunchServices stalls on Cryptex apps).
                let hasVisibleWindow: Bool = {
                    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
                    return list.contains { w in
                        (w[kCGWindowOwnerPID as String] as? pid_t) == running.processIdentifier
                            && (w[kCGWindowLayer as String] as? Int ?? -1) == 0
                            && ((w[kCGWindowBounds as String] as? [String: CGFloat])?["Height"] ?? 0) > 60
                    }
                }()
                if hasVisibleWindow { return nil }
                // Running with 0 visible windows (e.g. Safari/TextEdit closed all windows):
                // `/usr/bin/open -a` triggers macOS reopen cleanly in ~120ms and creates a window.
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                proc.arguments = ["-a", targetURL.path]
                if (try? proc.run()) != nil {
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0 { return nil }
                }
            }
            ws.openApplication(at: targetURL, configuration: cfg) { _, e in
                failed = e != nil
                done.signal()
            }
            if done.wait(timeout: .now() + 5) == .timedOut { return "open_timeout" }
            if failed {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                proc.arguments = activate ? ["-a", targetURL.path] : ["-g", "-a", targetURL.path]
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0 { return nil }
                } catch {}
                if let running, activate {
                    running.unhide()
                    if running.activate(options: [.activateAllWindows, .activateIgnoringOtherApps]) { return nil }
                }
                return "open_failed"
            }
            return nil
        case .folder(let path):
            // Finder, never the folder's default handler: a folder only ever shows in Finder.
            guard let finder = ws.urlForApplication(withBundleIdentifier: "com.apple.finder") else { return "open_failed" }
            ws.open([URL(fileURLWithPath: path, isDirectory: true)], withApplicationAt: finder, configuration: cfg) { _, e in
                failed = e != nil
                done.signal()
            }
        }
        if done.wait(timeout: .now() + 5) == .timedOut { return "open_timeout" }
        return failed ? "open_failed" : nil
    }

    /// Set by the session. Missing capture identity must never select a default browser.
    public var targetBrowser: () -> URL? = { nil }
    public var defaultHandler: (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) }

    /// With a target app, `open` may only bring that app forward.
    func isTargetApp(_ path: String) -> Bool {
        guard let t = targetApp?.lowercased() else { return true }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        if let running = Apps.find(t)?.bundleURL?.standardizedFileURL, running == url { return true }
        if url.deletingPathExtension().lastPathComponent.lowercased() == t { return true }
        return Bundle(url: url)?.bundleIdentifier?.lowercased() == t
    }

    /// `open "name"`: no input events. Dry-run resolves and reports only.
    /// Background opens without bringing anything forward; drive brings it
    /// forward. A session with a target app opens only that app. What the
    /// brain gets back is the kind (app or folder), never another app's name.
    func open(_ name: String) -> ExecOutcome {
        func fail(_ why: String) -> ExecOutcome { ExecOutcome(ok: false, error: why, via: "none") }
        // execute() refuses this first in Guide; kept here too so no path opens an app.
        if mode == .guide { return fail(Self.guideRefusal) }
        let target: OpenTarget
        do {
            if let url = try OpenTarget.linkURL(name) {
                var browser: URL?
                if targetApp != nil {
                    guard url.scheme?.lowercased() != "mailto", let app = targetBrowser() else {
                        return fail("off_target_app")
                    }
                    browser = app
                }
                target = .link(url: url, browser: browser)
            } else {
                guard let resolved = resolveOpen(name) else { return fail("open_not_found") }
                target = resolved
            }
        } catch let error as OpenTarget.LinkError {
            return fail(error.rawValue)
        } catch {
            return fail("open_invalid_url")
        }
        let kind: String
        switch target {
        case .link(let url, _):
            kind = url.scheme?.lowercased() == "mailto" ? "draft" : "url"
        case .app(let path):
            kind = "app"
            if !isTargetApp(path) { return fail("off_target_app") }
        case .folder:
            kind = "folder"
            if targetApp != nil { return fail("off_target_app") }
        }
        if mode == .dryRun {
            return ExecOutcome(ok: true, via: "dry-run", postedAt: clock.now(), observed: ["open": kind])
        }
        let t = clock.now()
        if let err = performOpen(target, mode == .drive) { return fail(err) }
        // In Drive mode, briefly wait until the opened app becomes frontmost (bounded <=0.65s)
        // so the very next screenshot already shows the target app window instead of triggering
        // a redundant second `open` turn.
        if mode == .drive, case .app(let path) = target {
            let bundleName = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            let targetPID = Apps.find(bundleName)?.processIdentifier
            let deadline = Date().addingTimeInterval(0.65)
            while Date() < deadline && !shouldAbort() {
                let front = frontmostPID()
                if let targetPID, front == targetPID { break }
                if targetPID == nil, let f = Apps.frontmost,
                   f.bundleURL?.standardizedFileURL.path == URL(fileURLWithPath: path).standardizedFileURL.path { break }
                usleep(40_000)
            }
        }
        // Background opens without bringing the app forward, so nothing says
        // where the next keys go: a `press cmd+l` straight after `open
        // "Safari"` came back as no_target_app, or went to the app used before.
        // The app just opened is now the one that receives pointless commands
        // (keys, typing) until a click names another.
        if mode == .background, held.isEmpty {
            switch target {
            case .app(let path):
                if let pid = runningPID(path) { lastPID = pid }
            case .link(let url, let browser):
                // A following key must not go to the app used before the link.
                lastPID = (browser ?? defaultHandler(url)).flatMap { runningPID($0.path) }
            case .folder: break
            }
        }
        return ExecOutcome(ok: true, via: "workspace", postedAt: t, observed: ["open": kind])
    }

    // MARK: - copy X Y W H

    /// Largest picture accepted for the clipboard (a full 1280 px frame as PNG is well under this).
    public static let maxClipboardPNG = 12 * 1024 * 1024

    /// Puts PNG data on the general pasteboard. Replaceable in tests.
    public var writeClipboard: (Data) -> Bool = { png in
        guard NSImage(data: png) != nil else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.setData(png, forType: .png)
    }

    /// `copy X Y W H`: the picture the brain sent with the command goes to the
    /// clipboard. No input events. Dry-run reports only; Guide refuses.
    public func copyPicture(_ png: Data?) -> ExecOutcome {
        func fail(_ why: String) -> ExecOutcome { ExecOutcome(ok: false, error: why, via: "none") }
        if mode == .guide { return fail(Self.guideRefusal) }
        guard let png, !png.isEmpty, png.count <= Self.maxClipboardPNG,
              png.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { return fail("bad_command: copy came without a picture") }
        if mode == .dryRun {
            return ExecOutcome(ok: true, via: "dry-run", postedAt: clock.now(), observed: ["copied": "picture"])
        }
        let t = clock.now()
        guard writeClipboard(png) else { return fail("copy_failed") }
        return ExecOutcome(ok: true, via: "clipboard", postedAt: t, observed: ["copied": "picture"])
    }

    /// The running process for an app bundle path. Replaceable in tests.
    public var runningPID: (String) -> pid_t? = { path in
        let url = URL(fileURLWithPath: path).standardizedFileURL
        return NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL == url }?.processIdentifier
    }

    // MARK: element commands (press #N, type #N "...", focus #N)

    /// Act on an element of an `ax.elements` table. Refuses an element that
    /// is not in the target app (`off_target_element`) and one whose role,
    /// name or frame changed since the table was sent (`stale_target`).
    /// Dry-run only re-reads it. Otherwise the AX action comes first; when the
    /// element has none, the command falls back to a click or typed keys at
    /// the element (the same path, and checks, as pixel commands).
    /// `axOnly` (the brain's fast safety path): never fall back to a click or
    /// typed keys at the element's centre when AX focus or press fails;
    /// refuse with `ax_focus_failed` instead, so the brain checks the line
    /// the normal way before it is sent again.
    public func executeElement(_ cmd: Command, node: AXNode, expected: ElementSnapshot, mapping: Mapping?,
                               axOnly: Bool = false) -> ExecOutcome {
        let selection = selectedAll
        selectedAll = nil
        func fail(_ why: String, _ detail: String? = nil) -> ExecOutcome {
            ExecOutcome(ok: false, error: why, via: "none", observed: detail.map { ["detail": $0] } ?? [:])
        }
        if mode == .guide && !cmd.isGuideSafe { return fail(Self.guideRefusal) }
        let pid: pid_t
        if let name = targetApp {
            guard let found = Apps.find(name)?.processIdentifier else { return fail("no_target_app") }
            pid = found
        } else if allowFrontmostElements, let front = frontmostPID() ?? Apps.frontmost?.processIdentifier, front != ownPID {
            pid = front
        } else {
            return fail("no_target_app")
        }
        guard expected.pid == pid, node.pid == pid else { return fail("off_target_element") }
        let now = ElementReader.snapshot(node)
        if let why = ElementCheck.changed(expected, now) { return fail("stale_target", why) }
        guard let now else { return fail("stale_target", "element gone") }
        let center = now.center.map { CGPoint(x: $0.x, y: $0.y) }
        if cmd.isShow {
            // Re-read and checked like any element line; then only shown.
            var out = ExecOutcome(ok: true, via: "overlay", postedAt: clock.now(), observed: node.summary, cursor: center)
            if now.frame.count == 4 { out.area = CGRect(x: now.frame[0], y: now.frame[1], width: now.frame[2], height: now.frame[3]) }
            return out
        }
        if case .focusElement = cmd {} else if !now.enabled { return fail("element_disabled") }
        if mode == .dryRun {
            return ExecOutcome(ok: true, via: "dry-run", postedAt: clock.now(), observed: node.summary, cursor: center)
        }
        if !held.isEmpty && lastPID != pid {
            releaseAll()
            return fail("target_changed")
        }
        lastPID = pid
        let app = AXNode.application(pid: pid)
        let t = clock.now()

        func focus() -> Bool {
            guard node.set(kAXFocusedAttribute, kCFBooleanTrue) else { return false }
            lastFocused = node
            return true
        }
        // The pixel path at the element's centre, for elements without the AX action.
        func atCenter(_ c: Command) -> ExecOutcome {
            if axOnly { return Self.axFocusFailed }
            guard let p = center, let m = mapping, let shot = m.toShot(Double(p.x), Double(p.y)) else {
                return fail("no_frame_mapping")
            }
            // In full-screen Drive mode, refuse fallback HID click if another process's window/notification covers the target.
            if targetApp == nil && allowFrontmostElements,
               let topPID = Apps.pidAt(p, excluding: [ownPID]), topPID != pid {
                return fail("off_target_window")
            }
            switch c {
            case .click: return execute(.click(x: shot.x, y: shot.y, button: .left, count: 1), mapping: m)
            default: return execute(c, mapping: m)
            }
        }

        /// In Drive mode with `smoothDriveGlide`, glide the real cursor to the element's center
        /// before performing AXPress / AXFocus — unless another app occludes it — then re-verify
        /// the element snapshot so hover shifts never click the wrong target.
        func glideBeforeAX() -> String? {
            guard mode == .drive, smoothDriveGlide, !axOnly, let p = center, screenBoundsAt(p) != nil else { return nil }
            let topPID = topPIDAt?(p) ?? Apps.pidAt(p, excluding: [ownPID])
            if let topPID, topPID != pid { return nil }
            do {
                try glideSystemCursor(to: p, flags: 0, pid: pid)
            } catch is DriveAbort {
                return "interrupted"
            } catch {
                return nil
            }
            let refreshed = ElementReader.snapshot(node)
            if ElementCheck.changed(expected, refreshed) != nil {
                return "stale_target"
            }
            return nil
        }

        switch cmd {
        case .pressElement:
            if node.isText {
                if let err = glideBeforeAX() { return fail(err) }
                if focus() {
                    if mode == .drive, let p = center { onDrivePointer?(p, true) }
                    return ExecOutcome(ok: true, via: "ax-focus", postedAt: t, observed: node.summary, cursor: center)
                }
            } else if node.actions.contains(kAXPressAction) {
                if let err = glideBeforeAX() { return fail(err) }
                if node.perform(kAXPressAction) {
                    if mode == .drive, let p = center { onDrivePointer?(p, true) }
                    return ExecOutcome(ok: true, via: "ax-press", postedAt: t, observed: node.summary, cursor: center)
                }
            }
            return atCenter(.click(x: 0, y: 0, button: .left, count: 1))
        case .focusElement:
            if let err = glideBeforeAX() { return fail(err) }
            if focus() {
                if mode == .drive, let p = center { onDrivePointer?(p, true) }
                return ExecOutcome(ok: true, via: "ax-focus", postedAt: t, observed: node.summary, cursor: center)
            }
            return atCenter(.click(x: 0, y: 0, button: .left, count: 1))
        case .typeElement(_, let text):
            if let selection {
                var out = replaceSelection(selection, text: text, pid: pid, requested: node, planned: [])
                if out.ok { out.cursor = center }
                return out
            }
            if let err = glideBeforeAX() { return fail(err) }
            var out = typeIntoElement(text, pid: pid, mapping: mapping, focus: {
                let ok = focus()
                if ok, mode == .drive, let p = center { onDrivePointer?(p, true) }
                return ok
            }, axOnly: axOnly,
                                      axInsert: { self.axType(text, app: app, planned: []) },
                                      clickCenter: { atCenter(.click(x: 0, y: 0, button: .left, count: 1)) })
            if out.ok { out.cursor = center }
            return out
        default:
            return fail("bad_command: not an element command")
        }
    }

    /// `type #N`: focus the field (or click it), insert the text through AX,
    /// else fall back to key events. In drive mode key events go to the
    /// system, that is to the frontmost app, and AX focus does not bring the
    /// target forward, so the fallback runs only while the target is
    /// frontmost: if it is not, the element's centre is clicked (the pixel
    /// path, with its window checks) and the target must then be frontmost,
    /// otherwise nothing is typed (`off_target_element`). Background mode
    /// posts keys to the target's pid, so it needs no such check.
    /// `axOnly`: no click at the centre; a field that refuses AX focus, or a
    /// drive-mode target that is not frontmost, refuses with `ax_focus_failed`.
    static let axFocusFailed = ExecOutcome(ok: false, error: "ax_focus_failed", via: "none",
                                           observed: ["detail": "the field refused AX focus; nothing was clicked or typed"])

    func typeIntoElement(_ text: String, pid: pid_t, mapping: Mapping?, focus: () -> Bool, axOnly: Bool = false,
                         axInsert: () -> ExecOutcome?, clickCenter: () -> ExecOutcome) -> ExecOutcome {
        var clicked = false
        if !focus() {
            if axOnly { return Self.axFocusFailed }
            let c = clickCenter()
            guard c.ok else { return c }
            clicked = true
        }
        if let out = axInsert() { return out }
        if mode == .drive && frontmostPID() != pid {
            if !clicked {
                if axOnly { return Self.axFocusFailed }
                let c = clickCenter()
                guard c.ok else { return c }
            }
            guard waitFrontmost(pid) else {
                return ExecOutcome(ok: false, error: "off_target_element", via: "none",
                                   observed: ["detail": "target app is not frontmost; keys would reach another app"])
            }
        }
        let prevPreferAX = preferAX
        preferAX = false
        defer { preferAX = prevPreferAX }
        return execute(.type(text: text), mapping: mapping)  // keys to the focused field
    }

    func waitFrontmost(_ pid: pid_t) -> Bool {
        let deadline = Date().addingTimeInterval(frontmostWait)
        while true {
            if frontmostPID() == pid { return true }
            if Date() >= deadline { return false }
            usleep(20_000)
        }
    }

    // MARK: - Stop

    /// Release every held key and button. Returns the names released
    /// (for `computer.input.nack.released`).
    @discardableResult
    public func releaseAll() -> [String] {
        selectedAll = nil
        let names = held.names
        guard !names.isEmpty else { return [] }
        // Esc twice, a takeover, a closed connection or a crash: the button
        // goes back to where it went down before it is let go.
        let evs = EventPlanner.releaseAll(&held, at: pressedAt.map { (x: Double($0.x), y: Double($0.y)) })
        pressedAt = nil
        switch mode {
        case .dryRun, .guide: break
        case .drive: for e in evs { try? poster.post(e, to: .system) }
        case .background:
            if let pid = lastPID { for e in evs { try? poster.post(e, to: .process(pid)) } }
        }
        return names
    }
}
