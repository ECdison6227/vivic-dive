import CoreGraphics
import Foundation
import FreefallClient
import FreefallCore
import Testing

@Suite("Skydive Cursor Glide, Atomic Abort & Top-Cloud Overlay")
struct SkydiveUpgradeTests {
    @Test("Glide duration stays visible at 30 fps, accelerates on rapid taps, and keeps straight 0.12s when reduced")
    func glideDurationCurve() {
        let short = Executor.glideDuration(distance: 45, rapid: false, reduced: false)
        let med = Executor.glideDuration(distance: 400, rapid: false, reduced: false)
        let far = Executor.glideDuration(distance: 2000, rapid: false, reduced: false)
        #expect(short >= 0.12 && short <= 0.22)
        #expect(med > short && med <= 0.40)
        #expect(far == 0.40)

        let rapid = Executor.glideDuration(distance: 100, rapid: true, reduced: false)
        let normal = Executor.glideDuration(distance: 100, rapid: false, reduced: false)
        #expect(rapid >= 0.12 && rapid <= normal)

        #expect(Executor.glideDuration(distance: 800, rapid: false, reduced: true) == 0.12)
        #expect(Executor.glideDuration(distance: 20, rapid: true, reduced: true) == 0.12)
    }

    @Test("Minimum-jerk arc stays inside display edges and supports straight Reduce Motion paths")
    func arcClampsAwayFromHotCorners() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let pts = Executor.minimumJerkArc(from: CGPoint(x: 40, y: 4), to: CGPoint(x: 1400, y: 4), bounds: bounds, steps: 16, inset: 8)
        #expect(pts.count == 16)
        for p in pts.dropLast() {
            #expect(p.x >= 8 && p.x <= 1432)
            #expect(p.y >= 8 && p.y <= 892)
        }
        #expect(pts.last == CGPoint(x: 1400, y: 4))

        let straight = Executor.minimumJerkArc(from: CGPoint(x: 100, y: 200), to: CGPoint(x: 500, y: 200), bounds: bounds, steps: 10, straight: true)
        for p in straight {
            #expect(abs(p.y - 200) < 0.001)
        }
    }

    @Test("Drive smooth glide aborts atomically before mouseDown on user takeover and notifies trail start")
    func driveGlideAbortsBeforeClick() {
        let poster = RecordingPoster()
        let exec = Executor(mode: .drive, targetApp: nil, poster: poster)
        exec.smoothDriveGlide = true
        exec.pointerLocation = { (100, 100) }
        exec.screenBoundsAt = { _ in CGRect(x: 0, y: 0, width: 1440, height: 900) }
        var startedDuration: Double = 0
        exec.onDriveGlideStart = { startedDuration = $0 }
        exec.shouldAbort = { poster.log.count >= 2 }

        let display = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1440, heightPt: 900, scale: 2)
        let mapping = Mapping(shotW: 1440, shotH: 900, display: display)
        let out = exec.execute(.click(x: 900, y: 500, button: .left, count: 1), mapping: mapping)
        #expect(startedDuration > 0.1)
        #expect(!out.ok)
        #expect(out.error == "interrupted")
        #expect(!poster.log.contains(where: { $0.0.kind == .mouseDown || $0.0.kind == .mouseUp }))
    }

    @MainActor @Test("Top-cloud status auto-expires for normal messages and persists for errors; Drive trail clears after glide")
    func topCloudStatusAndDriveTrail() {
        let m = BuddyModel()
        m.driveRealCursor = true
        let t0 = BuddyModel.now
        m.setCloudStatus("正在操作", duration: 2.0)
        #expect(m.cloudStatus == "正在操作")
        m.advance(pointer: CGPoint(x: 10, y: 10), now: t0 + 2.5)
        #expect(m.cloudStatus.isEmpty)

        // Generic English state labels stay expressed by the cloud's own eyes, never as a text pill.
        for generic in ["Listening", "Thinking", "Working", "Done", "Idle"] {
            m.setCloudStatus(generic, duration: 2.0)
            #expect(m.cloudStatus.isEmpty, "Expected generic state hidden: \(generic)")
        }

        m.showError("下载失败")
        #expect(m.cloudStatus == "下载失败")
        m.advance(pointer: CGPoint(x: 10, y: 10), now: t0 + 1.0)
        #expect(m.cloudStatus == "下载失败")

        m.beginDriveGlide(duration: 0.3)
        for i in 1...10 {
            m.advance(pointer: CGPoint(x: Double(i * 10), y: 200), now: t0 + Double(i) * 0.02)
        }
        if !Theme.Motion.reduce {
            #expect(m.driveTrail.count <= 8 && m.driveTrail.count >= 2)
        }
        m.advance(pointer: CGPoint(x: 100, y: 200), now: t0 + 2.0)
        #expect(m.driveTrail.isEmpty)
    }
}
