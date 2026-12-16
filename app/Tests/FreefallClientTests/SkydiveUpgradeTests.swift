import CoreGraphics
import Foundation
import FreefallClient
import FreefallCore
import Testing

@Suite("Skydive Cursor Glide, Atomic Abort & On-Device Stop Words")
struct SkydiveUpgradeTests {
    @Test("Minimum-jerk arc stays inside display edges (never clips macOS Hot Corners)")
    func arcClampsAwayFromHotCorners() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        // Glide along the very top edge where normal bow would otherwise shoot into negative y (Hot Corner / menu bar).
        let pts = Executor.minimumJerkArc(from: CGPoint(x: 40, y: 4), to: CGPoint(x: 1400, y: 4), bounds: bounds, steps: 16, inset: 8)
        #expect(pts.count == 16)
        for p in pts.dropLast() {
            #expect(p.x >= 8 && p.x <= 1432)
            #expect(p.y >= 8 && p.y <= 892)
        }
        #expect(pts.last == CGPoint(x: 1400, y: 4))
    }

    @Test("Drive smooth glide aborts atomically before mouseDown on user takeover")
    func driveGlideAbortsBeforeClick() {
        let poster = RecordingPoster()
        let exec = Executor(mode: .drive, targetApp: nil, poster: poster)
        exec.smoothDriveGlide = true
        exec.pointerLocation = { (100, 100) }
        exec.screenBoundsAt = { _ in CGRect(x: 0, y: 0, width: 1440, height: 900) }
        // Simulate user taking over after 2 glide moves
        exec.shouldAbort = { poster.log.count >= 2 }

        let display = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1440, heightPt: 900, scale: 2)
        let mapping = Mapping(shotW: 1440, shotH: 900, display: display)
        let out = exec.execute(.click(x: 900, y: 500, button: .left, count: 1), mapping: mapping)
        #expect(!out.ok)
        #expect(out.error == "interrupted")
        #expect(!poster.log.contains(where: { $0.0.kind == .mouseDown || $0.0.kind == .mouseUp }))
    }

    @Test("On-device Chinese stop-word detection separates final vs streaming partial prefixes")
    func onDeviceStopWordMatching() {
        for word in ["停", "停止", "停下", "停一下", "停停停", "别动", "暂停", "请停下", "stop"] {
            #expect(OnDeviceDictation.isExactStopWord(word), "Expected final stop word: \(word)")
        }
        // Prefix words of normal tasks ("暂停音乐", "停一下再帮我查天气") MUST NOT fire on streaming partials.
        for prefix in ["暂停", "停一下", "取消", "算了", "等等", "停"] {
            #expect(!OnDeviceDictation.isImmediatePartialStopWord(prefix), "Must not fire on partial: \(prefix)")
        }
        for urgent in ["停下", "别动", "停停停", "快停", "stop"] {
            #expect(OnDeviceDictation.isImmediatePartialStopWord(urgent), "Expected immediate partial stop: \(urgent)")
        }
        for task in ["暂停音乐", "停止计时器", "别动那个窗口", "停一下再帮我查天气", "打开微信"] {
            #expect(!OnDeviceDictation.isExactStopWord(task), "Expected non-stop task: \(task)")
        }

        // End-to-end action resolver: partial prefix vs final vs idle behavior
        #expect(OnDeviceDictation.resolveAction(text: "暂停", isFinal: false, isTaskBusy: true) == .partial)
        #expect(OnDeviceDictation.resolveAction(text: "停下", isFinal: false, isTaskBusy: true) == .stop)
        #expect(OnDeviceDictation.resolveAction(text: "别动", isFinal: false, isTaskBusy: false) == .partial)
        #expect(OnDeviceDictation.resolveAction(text: "停", isFinal: true, isTaskBusy: false) == .ignore)
        #expect(OnDeviceDictation.resolveAction(text: "暂停", isFinal: true, isTaskBusy: true) == .stop)
        #expect(OnDeviceDictation.resolveAction(text: "暂停音乐", isFinal: true, isTaskBusy: true) == .submit)
        #expect(OnDeviceDictation.resolveAction(text: "别动那个窗口", isFinal: true, isTaskBusy: true) == .submit)
        #expect(OnDeviceDictation.offlineDictationGuide.contains("系统设置"))
        #expect(OnDeviceDictation.offlineDictationGuide.contains("听写"))
    }
}
