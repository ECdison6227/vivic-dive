import AVFoundation
import Foundation
import Speech

/// Native Apple Silicon on-device Chinese/English speech dictation (`SFSpeechRecognizer`).
///
/// Designed for zero-key, click-to-talk accessibility:
/// - Click once to start listening (no holding down keys required).
/// - Streams live partial transcripts into the UI and caption overlay.
/// - Instantly triggers `onStopWord` on exact Chinese/English emergency stop phrases.
/// - Automatically finalizes after `silenceTimeout` seconds of post-speech pause.
public final class OnDeviceDictation {
    public var onPartial: ((String) -> Void)?
    public var onFinal: ((String) -> Void)?
    public var onStopWord: ((String) -> Void)?
    public var onLevel: ((Double) -> Void)?
    public var onError: ((String) -> Void)?
    public var onStateChanged: ((Bool) -> Void)?
    /// Whether a desktop task is actively running right now. Unmistakable partial stop
    /// words fire mid-sentence ONLY when a task is active, so saying "暂停音乐" while
    /// idle (or mid-phrase) never kills dictation prematurely.
    public var isTaskBusy: () -> Bool = { false }

    public private(set) var isListening = false
    public var silenceTimeout: TimeInterval = 1.25

    private let recognizer: SFSpeechRecognizer?
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var lastTranscript = ""
    private var delivered = false

    public static let exactStopWords: Set<String> = [
        "停", "停止", "停下", "停一下", "停下来", "先停", "先停一下", "快停", "停手",
        "别动", "别点了", "暂停", "取消", "算了", "不要了", "等等", "停停", "停停停",
        "stop", "stop it", "stop now", "cancel", "abort", "halt",
    ]

    /// Subset safe to trigger immediately on streaming partial transcripts while a task is running
    /// (never prefixes of normal requests like "暂停音乐" or "停一下再帮我查天气").
    public static let immediatePartialStopWords: Set<String> = [
        "停下", "停下来", "停手", "快停", "别动", "别点了", "停停", "停停停",
        "stop", "stop it", "stop now", "halt", "abort",
    ]

    private static func normalize(_ text: String) -> String {
        var stripped = text
            .lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        let prefixes = ["请", "帮我", "小v", "vivic", "hey ", "please "]
        for p in prefixes where stripped.hasPrefix(p) {
            stripped = String(stripped.dropFirst(p.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        return stripped
    }

    public enum DictationAction: Equatable, Sendable {
        case partial
        case stop
        case submit
        case ignore
    }

    public static let offlineDictationGuide = "请先在「系统设置 → 键盘 → 听写」开启中文离线听写，或直接打字输入"

    /// Decides what to do with a streaming partial or finalized transcript.
    /// - Streaming partials only trigger `.stop` for unmistakable emergency words while a task is busy.
    /// - Finalized stop words stop an active task, or are quietly ignored when idle (never sent as a task).
    public static func resolveAction(text: String, isFinal: Bool, isTaskBusy: Bool) -> DictationAction {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return .ignore }
        if !isFinal {
            return (isTaskBusy && isImmediatePartialStopWord(clean)) ? .stop : .partial
        }
        if isExactStopWord(clean) {
            return isTaskBusy ? .stop : .ignore
        }
        return .submit
    }

    public static func isExactStopWord(_ text: String) -> Bool {
        let s = normalize(text)
        return !s.isEmpty && exactStopWords.contains(s)
    }

    public static func isImmediatePartialStopWord(_ text: String) -> Bool {
        let s = normalize(text)
        return !s.isEmpty && immediatePartialStopWords.contains(s)
    }

    public init(localeIdentifier: String = "zh-CN") {
        let preferred = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier))
        self.recognizer = preferred ?? SFSpeechRecognizer()
    }

    public var isAvailableOnDevice: Bool {
        guard let r = recognizer else { return false }
        return r.isAvailable && r.supportsOnDeviceRecognition
    }

    public func start() {
        guard !isListening else { return }
        guard let recognizer, recognizer.isAvailable else {
            onError?("本机语音识别暂时不可用，请检查系统语言与语音设置")
            return
        }
        let status = SFSpeechRecognizer.authorizationStatus()
        if status == .notDetermined {
            SFSpeechRecognizer.requestAuthorization { [weak self] auth in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if auth == .authorized {
                        self.beginSession(with: recognizer)
                    } else {
                        self.onError?("请在系统设置 → 隐私与安全性 → 语音识别中允许 Vivic Dive")
                    }
                }
            }
            return
        }
        guard status == .authorized else {
            onError?("请在系统设置 → 隐私与安全性 → 语音识别中允许 Vivic Dive")
            return
        }
        beginSession(with: recognizer)
    }

    private func beginSession(with recognizer: SFSpeechRecognizer) {
        stopInternal(deliverPending: false)
        delivered = false
        lastTranscript = ""

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }
        self.request = req

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, _ in
            guard let self else { return }
            self.request?.append(buf)
            if let ch = buf.floatChannelData?[0] {
                let n = Int(buf.frameLength)
                if n > 0 {
                    var sum: Float = 0
                    for i in stride(from: 0, to: n, by: 4) { sum += ch[i] * ch[i] }
                    let rms = sqrt(Double(sum) / Double(max(1, n / 4)))
                    let norm = min(1.0, rms * 6.0)
                    DispatchQueue.main.async { self.onLevel?(norm) }
                }
            }
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            self.request = nil
            onError?("麦克风启动失败：\(error.localizedDescription)")
            return
        }

        isListening = true
        onStateChanged?(true)

        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, self.isListening else { return }
                if let result {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        self.lastTranscript = text
                        // Only fire mid-sentence stop on unmistakable emergency words while a task is active;
                        // phrases like "暂停" / "停一下" wait for finalization so "暂停音乐" is never cut off.
                        if !result.isFinal && Self.resolveAction(text: text, isFinal: false, isTaskBusy: self.isTaskBusy()) == .stop {
                            self.delivered = true
                            self.stopInternal(deliverPending: false)
                            self.onStopWord?(text)
                            return
                        }
                        self.onPartial?(text)
                        self.armSilenceTimer()
                    }
                    if result.isFinal {
                        self.finishAndDeliver()
                    }
                } else if let error {
                    // Normal cancellation or no-speech stop should not flash an error if we already heard text.
                    if !self.lastTranscript.isEmpty {
                        self.finishAndDeliver()
                    } else {
                        let ns = error as NSError
                        self.stopInternal(deliverPending: false)
                        if ns.code != 216 && ns.code != 1110 {
                            self.onError?("本机识别中断：\(error.localizedDescription)")
                        }
                    }
                }
            }
        }
    }

    private func armSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: silenceTimeout, repeats: false) { [weak self] _ in
            self?.finishAndDeliver()
        }
    }

    /// Manually stop listening and immediately submit whatever was recognized so far.
    public func stopAndSubmit() {
        guard isListening else { return }
        finishAndDeliver()
    }

    /// Cancel without submitting any text.
    public func cancel() {
        stopInternal(deliverPending: false)
    }

    private func finishAndDeliver() {
        guard !delivered else {
            stopInternal(deliverPending: false)
            return
        }
        delivered = true
        let text = lastTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        stopInternal(deliverPending: false)
        switch Self.resolveAction(text: text, isFinal: true, isTaskBusy: isTaskBusy()) {
        case .stop:
            onStopWord?(text)
        case .submit:
            onFinal?(text)
        case .ignore, .partial:
            onFinal?("")
        }
    }

    private func stopInternal(deliverPending: Bool) {
        silenceTimer?.invalidate()
        silenceTimer = nil
        if engine.isRunning {
            engine.stop()
        }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        request = nil
        task?.cancel()
        task = nil
        let wasListening = isListening
        isListening = false
        onLevel?(0)
        if wasListening {
            onStateChanged?(false)
        }
        if deliverPending, !delivered, !lastTranscript.isEmpty {
            delivered = true
            onFinal?(lastTranscript)
        }
    }
}
