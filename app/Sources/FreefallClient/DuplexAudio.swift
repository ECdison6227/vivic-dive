import AVFoundation
import AudioToolbox
import Foundation

/// Unified full-duplex macOS audio engine:
/// - Runs microphone capture AND 24 kHz voice playback inside ONE `AVAudioEngine`,
///   enabling Apple's Voice Processing IO (`setVoiceProcessingEnabled(true)`) so
///   speakerphone playback never triggers self-barge-in during live sessions.
/// - Gracefully handles `AVAudioEngineConfigurationChange` (headphone / AirPods
///   plug & unplug) without crashing.
/// - Tracks exact playback completion via generation-guarded `.dataPlayedBack`
///   callbacks so flushed buffers after `player.stop()` are never misreported as
///   played, and `onRunDrained` fires only after the server marks the run ended.
public final class DuplexAudioEngine {
    private let engine = AVAudioEngine()
    private lazy var player = AVAudioPlayerNode()
    private let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!

    private let micLock = NSLock()
    private var converter: PCMConverter?
    private var chunker = PCMChunker(chunkMs: 40, sampleRate: 24_000)

    private var playerAttached = false
    private var tapInstalled = false
    private var vpioActive = false
    private var configObserver: NSObjectProtocol?
    private var wantMic = false
    private var wantVPIO = true

    public private(set) var running = false
    public var deviceID: UInt32?

    // Run & playhead accounting (for exact live audio barge-in truncation)
    private let lock = NSLock()
    private var activeRunID: String?
    private var runGeneration: UInt64 = 0
    private var runStreamEnded = false
    private var scheduledMs: Double = 0
    private var playedMs: Double = 0
    private var chunkSeq: Int = 0
    private var pendingChunks: Int = 0

    public var onMicChunk: ((Data) -> Void)?
    public var onMicLevel: ((Double) -> Void)?
    public var onSpeakerLevel: ((Double) -> Void)?
    public var onChunkPlayed: ((String, String) -> Void)?
    public var onRunDrained: ((String) -> Void)?
    public var onPlaybackStopped: ((String, Double) -> Void)?

    public init() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
    }

    deinit {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func handleConfigurationChange() {
        // Audio hardware route changed (e.g. AirPods connected/disconnected):
        // mark stopped, drop old tap/converter cleanly, and rebuild on demand.
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        micLock.withLock {
            converter = nil
            _ = chunker.flush()
        }
        let wasRunning = running
        running = false
        if wasRunning {
            try? start(enableMic: wantMic, enableVPIO: wantVPIO)
        }
    }

    public func start(enableMic: Bool = true, enableVPIO: Bool = true) throws {
        wantMic = enableMic
        wantVPIO = enableVPIO
        if !playerAttached {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: playFormat)
            playerAttached = true
        }
        let input = engine.inputNode
        if enableMic, var id = deviceID, let unit = input.audioUnit {
            _ = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                     &id, UInt32(MemoryLayout<UInt32>.size))
        }
        if enableVPIO && !vpioActive {
            do {
                try input.setVoiceProcessingEnabled(true)
                vpioActive = true
            } catch {
                // Some virtual/Bluetooth devices refuse VPIO; degrade gracefully without failing Live mode.
                vpioActive = false
            }
        }
        if enableMic && !tapInstalled {
            let fmt = input.outputFormat(forBus: 0)
            micLock.withLock { converter = PCMConverter(from: fmt) }
            input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
                self?.handleMic(buf)
            }
            tapInstalled = true
        }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                if vpioActive {
                    try? input.setVoiceProcessingEnabled(false)
                    vpioActive = false
                    if tapInstalled {
                        input.removeTap(onBus: 0)
                        let fmt = input.outputFormat(forBus: 0)
                        micLock.withLock { converter = PCMConverter(from: fmt) }
                        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
                            self?.handleMic(buf)
                        }
                    }
                    try engine.start()
                } else {
                    if tapInstalled {
                        input.removeTap(onBus: 0)
                        tapInstalled = false
                    }
                    throw error
                }
            }
        }
        if engine.isRunning && !player.isPlaying { player.play() }
        running = engine.isRunning
    }

    public func beginRun(_ runID: String) {
        lock.withLock {
            runGeneration &+= 1
            activeRunID = runID
            runStreamEnded = false
            scheduledMs = 0
            playedMs = 0
            chunkSeq = 0
            pendingChunks = 0
        }
    }

    /// Called when the server signals the voice stream for `runID` has finished sending chunks.
    public func markRunEnded(_ runID: String) {
        let alreadyDrained = lock.withLock { () -> Bool in
            guard activeRunID == runID else { return false }
            runStreamEnded = true
            return pendingChunks == 0
        }
        if alreadyDrained {
            onSpeakerLevel?(0)
            onRunDrained?(runID)
        }
    }

    public func play(_ pcm: Data, runID: String? = nil) {
        let n = pcm.count / 2
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(n)) else { return }
        buf.frameLength = AVAudioFrameCount(n)
        var samples = [Int16](repeating: 0, count: n)
        _ = samples.withUnsafeMutableBytes { pcm.copyBytes(to: $0) }
        let dst = buf.floatChannelData![0]
        for i in 0..<n { dst[i] = Float(Int16(littleEndian: samples[i])) / 32768 }
        onSpeakerLevel?(AudioLevel.level(samples))

        if !running || !engine.isRunning {
            try? start(enableMic: wantMic, enableVPIO: wantVPIO)
        }
        guard engine.isRunning else { return }

        let durationMs = Double(n) / 24.0
        let (rid, cid, gen) = lock.withLock { () -> (String, String, UInt64) in
            let r = runID ?? activeRunID ?? "run_local"
            if activeRunID != r {
                runGeneration &+= 1
                activeRunID = r
                runStreamEnded = false
                scheduledMs = 0
                playedMs = 0
                chunkSeq = 0
                pendingChunks = 0
            }
            chunkSeq += 1
            pendingChunks += 1
            scheduledMs += durationMs
            return (r, "\(r)_c\(chunkSeq)", runGeneration)
        }

        player.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            let outcome = self.lock.withLock { () -> (valid: Bool, drained: Bool) in
                guard self.runGeneration == gen, self.activeRunID == rid else {
                    // Flushed by interruptAndFlush() or superseded by a newer run: never report as played.
                    return (false, false)
                }
                self.playedMs = min(self.scheduledMs, self.playedMs + durationMs)
                self.pendingChunks = max(0, self.pendingChunks - 1)
                return (true, self.pendingChunks == 0 && self.runStreamEnded)
            }
            guard outcome.valid else { return }
            self.onChunkPlayed?(rid, cid)
            if outcome.drained {
                self.onSpeakerLevel?(0)
                self.onRunDrained?(rid)
            }
        }
        if engine.isRunning && !player.isPlaying { player.play() }
    }

    /// Instant barge-in flush: bumps generation before `player.stop()` so flushed
    /// completion callbacks are ignored, and emits exact played_ms receipt.
    public func interruptAndFlush() {
        let snapshot: (String, Double)? = lock.withLock {
            runGeneration &+= 1
            guard let rid = activeRunID, scheduledMs > 0 else {
                activeRunID = nil
                runStreamEnded = false
                pendingChunks = 0
                return nil
            }
            let exact = playedMs
            activeRunID = nil
            runStreamEnded = false
            pendingChunks = 0
            scheduledMs = 0
            playedMs = 0
            return (rid, exact)
        }
        if playerAttached {
            player.stop()
            if engine.isRunning { player.play() }
        }
        onSpeakerLevel?(0)
        if let (rid, exact) = snapshot {
            onPlaybackStopped?(rid, exact)
        }
    }

    public func stopMic() {
        wantMic = false
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        let tail = micLock.withLock { chunker.flush() }
        if let tail { onMicChunk?(tail) }
        onMicLevel?(0)
    }

    public func stop() {
        stopMic()
        lock.withLock {
            runGeneration &+= 1
            activeRunID = nil
            runStreamEnded = false
            pendingChunks = 0
        }
        if playerAttached { player.stop() }
        if engine.isRunning { engine.stop() }
        running = false
        onSpeakerLevel?(0)
    }

    private func handleMic(_ buf: AVAudioPCMBuffer) {
        let out: (level: Double, chunks: [Data])? = micLock.withLock {
            if converter == nil { converter = PCMConverter(from: buf.format) }
            guard let samples = converter?.convert(buf), !samples.isEmpty else { return nil }
            return (AudioLevel.level(samples), chunker.push(samples))
        }
        guard let out else { return }
        let speakerActive = lock.withLock { pendingChunks > 0 }
        // Gentle client-side playback noise gate: while live audio is playing,
        // silence sub-speech room ticks/clicks (<0.18 normalized level) so faint noises
        // never trigger false barge-ins, while real human speech passes cleanly.
        let gateBlocked = speakerActive && out.level < 0.18
        onMicLevel?(gateBlocked ? 0 : out.level)
        for c in out.chunks {
            if gateBlocked {
                onMicChunk?(Data(count: c.count))
            } else {
                onMicChunk?(c)
            }
        }
    }
}
