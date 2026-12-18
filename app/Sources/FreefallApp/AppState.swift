import AppKit
import AVFoundation
import Combine
import FreefallClient
import FreefallCore
import Security
import SwiftUI
import UniformTypeIdentifiers

/// One executed line and its six clocks (ms), for the popover and History.
struct Step: Identifiable, Codable, Equatable {
    enum Status: String, Codable { case done, active, waiting, todo, failed }
    var id: String  // cmd_id
    var line: String
    var text: String  // plain words: "Typed \"Jev\""
    var status: Status
    var ok = true
    var via = ""
    var see: Double?, send: Double?, think: Double?, act: Double?, app: Double?, check: Double?
    var waitedMs: Double?  // confirmation wait inside Act
    var totalMs: Double { [see, send, think, act, app, check].compactMap { $0 }.reduce(0, +) }
}

struct TaskRecord: Identifiable, Codable, Equatable {
    /// A UUID the app assigns when it first sees the task. Older history.json
    /// records kept the brain's task id here; they still load.
    var id: String
    /// "<brain session>/<task id>": the brain numbers tasks from 1 in every
    /// session, so the raw task id is not unique. Nil in older records.
    var run: String?
    var title: String
    var state: String  // active | queued | done | stopped
    var started: Date
    var ended: Date?
    var mode: String
    var notes: [String] = []
    var steps: [Step] = []
    var duration: Double { (ended ?? Date()).timeIntervalSince(started) }
    var landed: Bool { state == "done" }
}

/// A request waiting for the brain. A string literal is a typed request.
struct PendingText: Equatable, ExpressibleByStringLiteral {
    var text: String
    var replay = false
    init(text: String, replay: Bool = false) {
        self.text = text
        self.replay = replay
    }
    init(stringLiteral value: String) { self.init(text: value) }
}

/// History bookkeeping: brain events land on the record of their own run.
enum TaskBook {
    static func run(session: String?, task: String) -> String { "\(session ?? "")/\(task)" }

    /// Applies a task update; a task first seen gets a new record (fresh
    /// UUID, start time and mode) even when an older run had the same task id.
    static func update(_ t: TaskUpdated, session: String?, mode: String, in tasks: inout [TaskRecord], now: Date = Date()) {
        let key = run(session: session, task: t.task_id)
        if let i = tasks.firstIndex(where: { $0.run == key }) {
            tasks[i].state = t.state
            tasks[i].title = t.title
            if let n = t.notes { tasks[i].notes = n }
            if t.state == "done" || t.state == "stopped" { tasks[i].ended = tasks[i].ended ?? now }
        } else {
            let ended: Date? = t.state == "done" || t.state == "stopped" ? now : nil
            tasks.insert(TaskRecord(id: UUID().uuidString, run: key, title: t.title, state: t.state, started: now, ended: ended,
                                    mode: mode, notes: t.notes ?? []), at: 0)
        }
        tasks = retainingHistory(tasks, session: session)
    }

    /// Keep the newest 200 finished records and this session's unfinished
    /// runs. An unfinished record of an earlier session (the app or the brain
    /// quit mid-task) never finishes, so it counts toward the 200 like a
    /// finished one instead of staying forever.
    static func retainingHistory(_ tasks: [TaskRecord], session: String?) -> [TaskRecord] {
        let prefix = run(session: session, task: "")
        var kept = 0
        return tasks.filter { task in
            if task.state == "active" || task.state == "queued", task.run?.hasPrefix(prefix) ?? false { return true }
            kept += 1
            return kept <= 200
        }
    }

    /// The active task of this session (never a stale record from history).
    static func activeIndex(session: String?, in tasks: [TaskRecord]) -> Int? {
        let prefix = run(session: session, task: "")
        return tasks.firstIndex { $0.state == "active" && ($0.run?.hasPrefix(prefix) ?? false) }
    }

    /// Records a finished command as a step of the active task, matching
    /// command ids within that record only.
    static func record(_ step: Step, session: String?, in tasks: inout [TaskRecord]) {
        guard let i = activeIndex(session: session, in: tasks) else { return }
        if let j = tasks[i].steps.firstIndex(where: { $0.id == step.id }) { tasks[i].steps[j] = step } else { tasks[i].steps.append(step) }
    }

    /// The step a clock report belongs to: command ids restart with each
    /// brain session, so only this session's records are searched.
    static func stepIndex(cmd: String, session: String?, in tasks: [TaskRecord]) -> (Int, Int)? {
        let prefix = run(session: session, task: "")
        for i in tasks.indices where tasks[i].run?.hasPrefix(prefix) ?? false {
            if let j = tasks[i].steps.firstIndex(where: { $0.id == cmd }) { return (i, j) }
        }
        return nil
    }
}

enum ConnectionStatus: Equatable { case off, connecting, connected, unreachable(String) }

/// The brain uses Listening between tasks even when the client microphone is closed.
struct MenuBarActivity {
    let label: BuddyState
    let microphoneOpen: Bool

    var displayLabel: BuddyState {
        guard label == .idle || label == .listening else { return label }
        return microphoneOpen ? .listening : .idle
    }

    var isActive: Bool {
        microphoneOpen || label == .thinking || label == .working || label == .waiting
    }
}

/// App-wide state. Settings persist in UserDefaults, history in Application
/// Support, API keys in the Keychain (never in files).
final class AppState: ObservableObject {
    /// Where settings persist. `--self-test` swaps in a throwaway suite before
    /// `shared` is first touched, so a test never changes the user's settings.
    /// Only the app's entry points set it. Tests pass their own store to
    /// `init(store:)` instead: tests run in parallel, and one that swapped this
    /// global changed the settings another test's AppState read.
    static var store = UserDefaults.standard
    /// Where task memory lives; `--self-test` points it at its own folder.
    static var memoryDirectory = MemoryStore.defaultDirectory
    static let shared = AppState(memory: MemoryStore(directory: memoryDirectory))

    @Published var mode: InputMode {
        didSet {
            defaults.set(mode.rawValue, forKey: "mode")
            if mode != oldValue, let active = session {
                active.close()
                session = nil
                status = .off
                // Live sends no request that would reconnect: without a new
                // session its open mic would stream to nothing.
                if live { connect() }
            }
        }
    }
    @Published var brainURL: String { didSet { defaults.set(brainURL, forKey: "brainURL") } }
    @Published var provider: String { didSet { defaults.set(provider, forKey: "provider") } }
    @Published var model: String { didSet { defaults.set(model, forKey: "model") } }
    @Published var openaiCompatibleBaseURL: String { didSet { defaults.set(openaiCompatibleBaseURL, forKey: "openaiCompatibleBaseURL") } }
    @Published var vivicVoiceURL: String { didSet { defaults.set(vivicVoiceURL, forKey: "vivicVoiceURL") } }
    @Published var driveConsent: Bool { didSet { defaults.set(driveConsent, forKey: "driveConsent"); if !driveConsent && mode == .drive { mode = .background } } }
    /// Ask before sending, deleting, paying or entering credentials (default
    /// on). Off: Freefall never asks. Sent to the brain in session.create.
    @Published var confirmRisky: Bool { didSet { defaults.set(confirmRisky, forKey: "confirmRisky"); captureChanged(oldValue != confirmRisky) } }
    @Published var countdown: Int {
        didSet {
            let clamped = min(10, max(1, countdown))
            if clamped != countdown {
                countdown = clamped
                return
            }
            defaults.set(countdown, forKey: "countdown")
            session?.confirmCountdown = Double(countdown)
        }
    }
    @Published var showBuddy: Bool { didSet { defaults.set(showBuddy, forKey: "showBuddy"); overlay.model.visible = showBuddy } }
    @Published var followCursor: Bool { didSet { defaults.set(followCursor, forKey: "followCursor"); overlay.model.followPointer = followCursor } }
    @Published var speed: Double { didSet { defaults.set(speed, forKey: "speed") } }
    @Published var letModelSeeFreefall: Bool { didSet { defaults.set(letModelSeeFreefall, forKey: "seeFreefall") } }
    /// Drawings (Settings > General): the model may draw on screen, sees its
    /// own drawings in the frames (on by default, so it can check them), and
    /// the companion glides at this speed.
    @Published var drawingOn: Bool {
        didSet { defaults.set(drawingOn, forKey: "drawingOn"); overlay.drawing.store.setPaused(!drawingOn) }
    }
    @Published var drawingsVisible: Bool {
        didSet {
            defaults.set(drawingsVisible, forKey: "drawingsVisible")
            overlay.drawing.setVisibleToModel(drawingsVisible)
            captureChanged(oldValue != drawingsVisible)
        }
    }
    @Published var cursorSpeed: Theme.Buddy.Speed {
        didSet { defaults.set(cursorSpeed.rawValue, forKey: "cursorSpeed"); Theme.Buddy.speed = cursorSpeed }
    }
    /// Screen-edge ambient glow intensity (Settings > General).
    @Published var auraIntensity: AuraIntensity {
        didSet { defaults.set(auraIntensity.rawValue, forKey: "auraIntensity"); overlay.model.auraSetting = auraIntensity }
    }
    /// Huawei SuperHub / Yoink style edge-docking AI file staging hub.
    @Published var hubEnabled: Bool {
        didSet { defaults.set(hubEnabled, forKey: "hubEnabled"); hubVisibilityChanged?(hubEnabled) }
    }
    var hubVisibilityChanged: ((Bool) -> Void)?
    var toggleTaskQueuePanel: () -> Void = {}
    var toggleHubPanel: () -> Void = {}
    @Published var hubPanelOpenSignal = false

    // Real-time task queue & AI file staging hub state
    @Published var liveQueueSeq: Int = 0
    @Published var liveQueueItems: [LiveQueueItem] = []
    @Published var liveQueueHistory: [LiveQueueItem] = []
    @Published var hubItems: [StagedHubItem] = []
    @Published var hubGroups: [String] = []
    @Published var latestLiveCard: LiveCardEvent?

    var auraPhaseColor: Color {
        switch overlay.model.auraPhase {
        case .listening: return Theme.Palette.sky
        case .thinking: return Color(nsColor: NSColor(hex: 0x3B82F6))
        case .acting: return Theme.Palette.canopy
        case .speaking: return Theme.Palette.landed
        case .waiting, .interrupted: return Theme.Palette.hold
        case .error: return Theme.Palette.cutaway
        case .idle: return status == .connected ? Theme.Palette.landed : Theme.Palette.ink3
        }
    }
    @Published var onboarded: Bool { didSet { defaults.set(onboarded, forKey: "onboarded") } }
    /// `screen` (default): the whole display goes to the model. `app`: Private
    /// mode, only `privateApp`'s windows.
    @Published var captureMode: CaptureMode { didSet { defaults.set(captureMode.rawValue, forKey: "captureMode"); captureChanged(oldValue != captureMode) } }
    @Published var privateApp: String { didSet { defaults.set(privateApp, forKey: "privateApp"); captureChanged(oldValue != privateApp && captureMode == .app) } }
    /// The companies the user accepted in the disclosure (what Freefall
    /// sends, and to whom). Stored as a set, so turning Live on or switching
    /// the model to a company not in it asks again before any frame or audio
    /// goes there.
    @Published var consent: Disclosure.Consent {
        didSet { defaults.set(consent.stored, forKey: "disclosureRecipients") }
    }
    /// Live was asked for, but its company is not accepted yet: the
    /// disclosure names it, and accepting turns Live on.
    @Published var wantsLive = false
    /// Who receives data right now (with the Live model while Live is on or asked for).
    var shownRecipients: [String] { recipients(includeLive: cloudLiveActive || wantsLive) }
    /// Accepted, and the acceptance covers everyone who would receive data now.
    /// No frame is sent before this (connect() waits for it).
    var disclosureAccepted: Bool { consent.covers(shownRecipients) }
    /// Set when something wanted to connect before the disclosure was accepted.
    @Published var needsDisclosure = false
    /// Shows the disclosure window (set by the app delegate).
    var showDisclosure: () -> Void = {}

    @Published var autoStartBrain: Bool { didSet { defaults.set(autoStartBrain, forKey: "autoStartBrain") } }
    /// Settings > Startup: check GitHub for a signed newer release once a day.
    /// Off by default: until it is on, or the user clicks "Check for Updates...",
    /// Freefall makes no update request. It only tells; it never downloads by itself.
    @Published var updateDaily: Bool { didSet { defaults.set(updateDaily, forKey: "updateDailyCheck") } }
    /// Set by the update controller: one line in the popover when the daily check found a release.
    @Published var updateNote: String?
    /// Told after each brain start (updates: two failures in a row offer the previous version).
    var brainHealth: (Bool) -> Void = { _ in }
    /// The popover's "Download…" on the update note (set by the app delegate).
    var openUpdate: () -> Void = {}
    static let cloudListenProvider = "deepseek-listen:asr"
    @Published var cloudListenActive = false
    /// Spoken language, ISO 639-1 ("" = detect).
    @Published var voiceLanguage: String { didSet { defaults.set(voiceLanguage, forKey: "voiceLanguage") } }
    /// How much pointer motion counts as "you took control" in Drive and Dry-run.
    @Published var pointerTolerance: PointerTolerance {
        didSet {
            defaults.set(pointerTolerance.rawValue, forKey: "pointerTolerance")
            if pointerTolerance != oldValue, session != nil { connect() }  // the input tap reads it at session start
        }
    }

    // Spoken replies (Settings > Voice). Applied to the next session.
    @Published var voiceOn: Bool { didSet { defaults.set(voiceOn, forKey: "voiceOn"); speechChanged() } }
    @Published var voiceEngine: SpeechSettings.Engine { didSet { defaults.set(voiceEngine.rawValue, forKey: "voiceEngine"); speechChanged() } }
    @Published var voiceName: String { didSet { defaults.set(voiceName, forKey: "voiceName"); speechChanged() } }
    @Published var voiceRate: Double { didSet { defaults.set(voiceRate, forKey: "voiceRate"); speechChanged() } }

    /// Vivic Live plays spoken audio by default except in the text-only Dive model;
    /// other live providers play when Speak replies is enabled. Never in quietSessions.
    var liveVoice: Bool {
        if quietSessions || liveProvider == LiveProviders.vivicDive { return false }
        let vendor = liveProvider.split(separator: ":").first?.lowercased() ?? ""
        if ["vivic", "vivic-live", "duplex-live"].contains(vendor) { return true }
        return voiceOn
    }

    var speechSettings: SpeechSettings {
        SpeechSettings(enabled: voiceOn, engine: voiceEngine, voice: voiceName.isEmpty ? nil : voiceName, rate: voiceRate)
    }

    /// The running session keeps its engine; swap it for the new settings.
    func speechChanged() {
        session?.speakLive = liveVoice
        session?.setSpeech(speechSettings, key: { KeychainStore.read(account: "OPENAI_API_KEY") })
    }

    /// "Play a test reply" (onboarding and Settings > Voice): one fixed line in
    /// the picked voice. No microphone, no brain. The cloud voice sends only
    /// this line to OpenAI, and only with its key saved; otherwise it plays on this Mac.
    static let testReplyText = "Hi, I'm Vivic Dive. Press the talk shortcut to start listening, and press again to stop."
    var testVoice: SpeechEngine?

    func playTestReply(_ text: String = AppState.testReplyText) {
        testVoice?.stop()
        var s = speechSettings
        s.enabled = true
        testVoice = Speech.make(s, openAIKey: { KeychainStore.read(account: "OPENAI_API_KEY") })
        testVoice?.speak(text)
    }

    /// Opens onboarding again (Settings > General). Set by the app delegate.
    var runOnboarding: () -> Void = {}

    /// Shortcuts, microphone and memory (one JSON value in UserDefaults).
    @Published var companion: CompanionSettings {
        didSet {
            companion.save(to: defaults)
            if companion.talk != oldValue.talk || companion.stop != oldValue.stop || companion.open != oldValue.open {
                shortcutsChanged?()
            }
            if companion.memoryEnabled != oldValue.memoryEnabled { sendMemory() }
        }
    }
    /// Set by the app delegate: re-register the global shortcuts.
    var shortcutsChanged: (() -> Void)?
    /// A shortcut another app or macOS already holds, in plain words.
    @Published var shortcutNote: String?
    /// Why the open shortcut does not work on this Mac (set when shortcuts
    /// are registered); nil when it works. Settings and onboarding show it.
    @Published var openShortcutNote: String?
    /// The open shortcut, only when it works on this Mac.
    var workingOpenShortcut: Shortcut? { openShortcutNote == nil ? companion.open : nil }
    /// Set on the launch where a saved ⌃Space was changed to ⌃⇧Space.
    @Published var talkMovedNote: String?
    /// The latest answer Freefall gave in words (Copy / Insert).
    @Published var answer: String?
    @Published var answerNote: String?
    let memory: MemoryStore
    let loginItem: LaunchAtLogin
    let microphones: AudioInputListing
    var pasteboard: PasteboardWriting = SystemPasteboard()

    @Published var status: ConnectionStatus = .off
    @Published var label: BuddyState = .idle
    @Published var tasks: [TaskRecord] = []
    @Published var draft = ""
    @Published var live = false
    @Published var liveDetail: String?
    @Published var liveProvider: String { didSet { defaults.set(liveProvider, forKey: "liveProvider") } }
    /// Opt-in Alibaba Cloud Bailian Qwen Omni realtime audio+video mode (v0.9.0).
    /// Off by default so v0.8.0 DeepSeek listening stays the rock-solid default & fallback.
    @Published var qwenRealtimeEnabled: Bool { didSet { defaults.set(qwenRealtimeEnabled, forKey: "qwenRealtimeEnabled") } }
    /// Set when Qwen realtime disconnects mid-session and automatically falls back to DeepSeek ASR.
    @Published var listenFallbackActive = false
    var activeListenProvider: String {
        (qwenRealtimeEnabled && !listenFallbackActive) ? LiveProviders.qwenRealtime : Self.cloudListenProvider
    }
    /// One line about the brain: who runs it, or what went wrong, in plain words.
    @Published var brainNote: String?
    /// "Use my ChatGPT plan": is the user's Codex CLI there and signed in (category only).
    @Published var chatgptSignIn: ChatGPTPlan.SignIn = .unchecked
    /// Onboarding's "Signed in on this Mac": each agent CLI's own status check (category only).
    @Published var agentAccounts: [AgentCLI: AgentAccount] = [:]
    /// The onboarding page a first run left off on (`OnboardingStep.key`), so a
    /// relaunch (macOS asks to quit and reopen after Screen Recording) resumes there.
    var onboardingResumeStep: String? {
        get { defaults.string(forKey: "onboardingStep") }
        set { defaults.set(newValue, forKey: "onboardingStep") }
    }
    /// The first-run dry run: nil = not run, else what happened.
    @Published var demo: DemoState = .idle

    enum DemoState: Equatable { case idle, running, done(planned: Int, said: String), failed(String) }

    let defaults: UserDefaults
    let overlay = OverlayController()
    let brain = BrainProcess()
    var saveKey: (String, String) -> Bool = { KeychainStore.save($0, account: $1) }
    /// Keychain read for the brain we start; `--self-test` reads nothing.
    var brainKeys: ([String]) -> [String: String] = { KeychainStore.keys(for: $0) }
    /// Is a key saved for this account (existence only); `--shot` answers without the Keychain.
    var keyIsSaved: (String) -> Bool = { AppState.keyPresence.has($0) }
    /// Remembered for a few seconds: the popover's model card asks on every redraw.
    static let keyPresence = KeyPresence(lookup: { KeychainStore.has(account: $0) })
    /// `--self-test` sessions: no screen capture (plain gray frames instead),
    /// no input tap, no Drop flight and no voice, so its dry run asks for no
    /// permission, records nothing, draws nothing on screen and stays silent.
    var quietSessions = false
    var pendingText: [PendingText] = []
    var forcedMode: InputMode?
    var session: ClientSession?
    let mic = MicStreamer()
    var cloudLiveActive: Bool { live && !cloudListenActive }
    var audioSeq: UInt32 = 0
    var confirmStarted: [String: Date] = [:]
    /// The brain session task and command ids belong to (set on connect).
    var brainSession: String?

    /// `store`: where settings persist (default: `AppState.store`, read once here).
    init(store: UserDefaults = AppState.store, memory: MemoryStore = MemoryStore(),
         loginItem: LaunchAtLogin = LaunchAtLogin(), microphones: AudioInputListing = CoreAudioInputs()) {
        self.defaults = store
        self.memory = memory
        self.loginItem = loginItem
        self.microphones = microphones
        let d = store
        // Not ⌃Space on a Mac where macOS switches the input source on it: the
        // default, and a saved ⌃Space once (the popover says so). Sample and
        // self-test settings keep the plain default.
        var talkMoved = false
        if d === UserDefaults.standard {
            let loaded = CompanionSettings.load(from: d, symbolicHotKeys: AppState.symbolicHotKeys,
                                                keyboardSources: AppState.keyboardSources)
            companion = loaded.settings
            talkMoved = loaded.moved
        } else {
            companion = CompanionSettings.load(from: d)
        }
        mode = InputMode(rawValue: d.string(forKey: "mode") ?? "") ?? .drive
        brainURL = d.string(forKey: "brainURL") ?? Freefall.defaultBrainURL
        let savedProvider = d.string(forKey: "provider") ?? "DeepSeek"
        provider = savedProvider
        model = d.string(forKey: "model") ?? BrainLaunch.provider(named: savedProvider).defaultModel
        openaiCompatibleBaseURL = d.string(forKey: "openaiCompatibleBaseURL") ?? ""
        vivicVoiceURL = d.string(forKey: "vivicVoiceURL") ?? "wss://edsionc.top/duplex/v1/realtime"
        driveConsent = d.object(forKey: "driveConsent") as? Bool ?? true
        confirmRisky = d.object(forKey: "confirmRisky") as? Bool ?? true
        let storedCountdown = d.object(forKey: "countdown") as? Int ?? 3
        countdown = min(10, max(1, storedCountdown))
        showBuddy = d.object(forKey: "showBuddy") as? Bool ?? true
        followCursor = d.object(forKey: "followCursor") as? Bool ?? false
        speed = d.object(forKey: "speed") as? Double ?? 0.5
        letModelSeeFreefall = d.bool(forKey: "seeFreefall")
        drawingOn = d.object(forKey: "drawingOn") as? Bool ?? true
        drawingsVisible = d.object(forKey: "drawingsVisible") as? Bool ?? true
        cursorSpeed = Theme.Buddy.Speed(rawValue: d.string(forKey: "cursorSpeed") ?? "") ?? .normal
        auraIntensity = AuraIntensity(rawValue: d.string(forKey: "auraIntensity") ?? "") ?? .standard
        hubEnabled = d.object(forKey: "hubEnabled") as? Bool ?? false
        onboarded = d.bool(forKey: "onboarded")
        captureMode = CaptureMode(rawValue: d.string(forKey: "captureMode") ?? "") ?? .defaultMode
        privateApp = d.string(forKey: "privateApp") ?? ""
        consent = Disclosure.Consent()
        liveProvider = LiveProviders.forApp(d.string(forKey: "liveProvider"))
        qwenRealtimeEnabled = d.bool(forKey: "qwenRealtimeEnabled")
        autoStartBrain = d.object(forKey: "autoStartBrain") as? Bool ?? true
        updateDaily = d.bool(forKey: "updateDailyCheck")  // off unless turned on
        voiceLanguage = d.string(forKey: "voiceLanguage") ?? ""
        // Answers are written on screen; speaking them is opt-in (off until turned on).
        voiceOn = d.object(forKey: "voiceOn") as? Bool ?? false
        voiceEngine = SpeechSettings.Engine(rawValue: d.string(forKey: "voiceEngine") ?? "") ?? .system  // cloud is opt-in
        voiceName = d.string(forKey: "voiceName") ?? ""
        voiceRate = d.object(forKey: "voiceRate") as? Double ?? 0.5
        pointerTolerance = PointerTolerance(rawValue: d.string(forKey: "pointerTolerance") ?? "") ?? .standard
        tasks = HistoryStore.load()
        // Before the set existed a plain flag was stored. An old `true`
        // counts as accepted for the current recipients (Live off): turning
        // Live on, or a new company, asks again.
        consent = Disclosure.Consent.load(stored: d.stringArray(forKey: "disclosureRecipients"),
                                          legacyAccepted: d.bool(forKey: "disclosureAccepted"),
                                          legacyRecipients: { self.recipients(includeLive: false) })
        if d.object(forKey: "disclosureAccepted") != nil {
            d.set(consent.stored, forKey: "disclosureRecipients")
            d.removeObject(forKey: "disclosureAccepted")
        }
        if talkMoved { talkMovedNote = SystemShortcuts.movedNote() }
        Theme.Buddy.speed = cursorSpeed  // didSet does not run in init
        overlay.model.auraSetting = auraIntensity
        overlay.drawing.setVisibleToModel(drawingsVisible)
        if !drawingOn { overlay.drawing.store.setPaused(true) }
    }

    /// macOS's own shortcut table and enabled keyboards (read-only preferences).
    static var symbolicHotKeys: [String: Any]? {
        UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys")
    }
    static var keyboardSources: Int {
        SystemShortcuts.keyboardSources(
            UserDefaults(suiteName: "com.apple.HIToolbox")?.array(forKey: "AppleEnabledInputSources") as? [[String: Any]])
    }

    var providerSpec: String { BrainLaunch.spec(provider: provider, model: model) }

    /// Override any legacy speech model in the local brain configuration.
    var brainArguments: [String] {
        ["--stt", "deepseek:asr"] + BrainLaunch.Voice(language: voiceLanguage).serveArguments
    }

    /// What the connected brain says about its speech-to-text
    /// (`session.created.voice_local`); nil before it says so or for an older brain.
    @Published var brainReportsVoiceLocal: Bool?

    /// True only when the connected brain reported that the voice stays on
    /// this Mac: what the disclosure says, and what drops the Live model's
    /// company from the recipients. The setting alone never counts.
    var voiceStaysLocal: Bool { BrainLaunch.Voice.staysLocal(brainReported: brainReportsVoiceLocal) }

    // MARK: - What leaves the Mac

    /// The planner, configured ASR, optional Live provider and safety checker.
    func recipients(includeLive: Bool) -> [String] {
        var names = Disclosure.recipients(provider: provider, model: model,
                                          liveProvider: includeLive ? LiveProviders.forApp(liveProvider) : nil,
                                          openAIKey: keyIsSaved("OPENAI_API_KEY"), localBaseURL: localBaseURL,
                                          voiceLocal: voiceStaysLocal)
        if !voiceStaysLocal && keyIsSaved("DEEPSEEK_API_KEY") && !names.contains("DeepSeek") {
            names.append("DeepSeek")
        }
        if !voiceStaysLocal && qwenRealtimeEnabled && !names.contains("Alibaba Cloud") {
            names.append("Alibaba Cloud")
        }
        return names
    }

    /// Where the Local (Ollama) model runs, as the brain will read it.
    var localBaseURL: String? { brainBaseURL(vendor: "ollama") }

    /// A vendor's custom base URL as the brain will read it (environment, then
    /// its config file); nil for the company's own API. The onboarding key
    /// check sends the key there, as the brain will.
    func brainBaseURL(vendor: String) -> String? {
        let config = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/freefall/config.toml")
        return Disclosure.baseURL(vendor: vendor, env: ProcessInfo.processInfo.environment,
                                  configText: try? String(contentsOf: config, encoding: .utf8))
    }

    /// Who receives per-app notes (the planner only), named like the disclosure.
    var notesRecipient: String? {
        Disclosure.notesRecipient(provider: provider, model: model, localBaseURL: localBaseURL)
    }

    var disclosureText: String {
        Disclosure.firstRun(recipients: shownRecipients, voiceLocal: voiceStaysLocal, memoryOn: companion.memoryEnabled)
    }

    /// The app Private mode shares, nil when none is picked.
    var sharedApp: String? { privateApp.isEmpty ? nil : privateApp }

    var menuBarActivity: MenuBarActivity {
        MenuBarActivity(label: status == .connected ? label : .idle, microphoneOpen: live)
    }

    /// The streaming indicator line, while connected.
    var sendingText: String {
        Disclosure.indicator(capture: captureMode, targetApp: sharedApp, recipients: recipients(includeLive: cloudLiveActive),
                             active: menuBarActivity.isActive, voiceLocal: voiceStaysLocal)
    }

    /// Apps Private mode can share: running apps with a Dock icon, not Freefall.
    static func shareableApps() -> [String] {
        let own = ProcessInfo.processInfo.processIdentifier
        let names = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != own }
            .compactMap(\.localizedName)
        return Array(Set(names)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// A capture change takes effect on a fresh session.
    func captureChanged(_ changed: Bool) {
        guard changed, session != nil else { return }
        connect()
    }

    func acceptDisclosure() {
        let wanted = needsDisclosure  // something tried to connect before
        let liveWanted = wantsLive
        consent.accept(shownRecipients)
        needsDisclosure = false
        wantsLive = false
        if liveWanted {
            setLive(true)  // connects too when needed
        } else if wanted || !pendingText.isEmpty || demo == .running {
            connect()
        }
    }

    /// Shown under the disclosure when it comes back: the companies added
    /// since the user last agreed (nil on the first run).
    var disclosureNewLine: String? {
        consent.accepted == nil ? nil : Disclosure.newRecipientsLine(consent.unaccepted(shownRecipients))
    }

    var menuBarTitle: String {
        Disclosure.menuBarTitle(capture: captureMode, targetApp: sharedApp, recipients: recipients(includeLive: cloudLiveActive),
                                active: menuBarActivity.isActive)
    }

    /// What the session gets: Demo forces dry run whatever the mode switch says.
    var effectiveMode: InputMode {
        BrainLaunch.effectiveMode(requested: forcedMode ?? mode, provider: provider, driveConsent: driveConsent)
    }

    /// Keychain accounts handed to the brain we start, as environment variables
    /// of that process only: the selected provider's, the Live model's, and
    /// OpenAI's (safety checker) and DeepSeek's (ASR). Only for our own brain.
    var keyAccountsForBrain: [String] {
        BrainLaunch.brainKeyAccounts(provider: provider, liveProvider: LiveProviders.forApp(liveProvider),
                                     qwenRealtime: qwenRealtimeEnabled)
    }

    /// What to say when the app uses a brain it did not start.
    var externalBrainNote: String {
        let account = BrainLaunch.provider(named: provider).keyAccount
        return BrainLaunch.externalBrainNote(brainURL: brainURL, provider: provider,
                                             keySaved: account.map { KeychainStore.has(account: $0) } ?? false)
    }

    /// Plain-words check before a real run: does the picked provider have a key?
    var missingKey: String? {
        let p = BrainLaunch.provider(named: provider)
        guard let account = p.keyAccount, !KeychainStore.has(account: account) else { return nil }
        return "\(p.name) needs a key. Paste it in Settings > Models."
    }

    var current: TaskRecord? { TaskBook.activeIndex(session: brainSession, in: tasks).map { tasks[$0] } }
    var recent: [TaskRecord] { Array(tasks.filter { $0.state != "active" }.prefix(3)) }

    // MARK: - Session

    private var connectionAttempt = UUID()

    /// Start the local brain if needed (and allowed), then open the session.
    func connect() {
        let attempt = UUID()
        connectionAttempt = attempt
        session?.close()
        session = nil
        brainReportsVoiceLocal = nil  // the next brain says for itself
        // Nothing is captured or sent before the user accepted the disclosure.
        guard disclosureAccepted else {
            status = .off
            needsDisclosure = true
            showDisclosure()
            return
        }
        guard let url = BrainLaunch.sessionURL(brainURL) else {
            let why = "Enter a valid ws:// or wss:// address in Settings > Brain."
            status = .unreachable(why)
            brainNote = why
            failPending(why)
            endLiveWithoutSession()
            return
        }
        status = .connecting
        guard autoStartBrain, BrainLaunch.localEndpoint(url.absoluteString) != nil else {
            brainNote = brain.running ? nil : externalBrainNote  // keys are never pushed to a brain we did not start
            openSession(at: url)
            return
        }
        brainNote = brain.running ? nil : "Starting the brain"
        ensureBrain(url.absoluteString) { [weak self] outcome in
            // A newer connect() owns the session now; this completion is stale.
            guard let self, self.connectionAttempt == attempt else { return }
            if case .failed = outcome { self.brainHealth(false) } else if outcome == .started { self.brainHealth(true) }
            switch outcome {
            case .started:
                self.brainNote = nil
                self.openSession(at: url)
            case .alreadyRunning:
                self.brainNote = self.brain.running ? nil : self.externalBrainNote
                self.openSession(at: url)
            case .failed(let why):
                self.brainNote = why
                self.status = .unreachable(why)
                self.failPending(why)
                self.endLiveWithoutSession()
            }
        }
    }

    /// Starts the brain we own (or finds one running), then calls `done` on
    /// the main queue; replaced in tests so no real brain starts.
    lazy var ensureBrain: (String, @escaping (BrainProcess.Outcome) -> Void) -> Void = { [unowned self] url, done in
        let accounts = self.keyAccountsForBrain
        let read = self.brainKeys
        var extraEnv: [String: String] = [:]
        let customURL = self.openaiCompatibleBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if self.provider == "OpenAI-Compatible", !customURL.isEmpty { extraEnv["FREEFALL_OPENAI_COMPATIBLE_BASE_URL"] = customURL }
        let voiceURL = self.vivicVoiceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !voiceURL.isEmpty { extraEnv["VIVIC_VOICE_URL"] = voiceURL }
        self.brain.ensure(brainURL: url, providerSpec: self.providerSpec, arguments: self.brainArguments,
                          extraEnv: extraEnv, keys: { read(accounts) }, done: done)
    }

    enum VisionMode: String {
        case deepSeek = "DeepSeek"
        case dashScope = "DashScope"
        case gateway = "OpenAI-Compatible"

        var provider: BrainLaunch.Provider { BrainLaunch.provider(named: rawValue) }
    }

    /// Saves visual brain, optional Qwen realtime fast mode (single-key or hybrid with DeepSeek/gateway),
    /// DeepSeek ASR fallback key, and optional Vivic Live key.
    func saveSimpleConnection(
        visionURL: String,
        visionModel: String,
        visionKey: String?,
        voiceURL: String,
        voiceKey: String?,
        voiceProvider: String? = nil,
        visionMode: VisionMode = .gateway,
        deepSeekKey: String? = nil,
        qwenRealtimeEnabled: Bool = false,
        dashScopeKey: String? = nil
    ) -> Bool {
        let cleanVisionURL = visionURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModel = visionModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanVoiceURL = voiceURL.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let account = visionMode.provider.keyAccount else { return false }
        let keys: [(String, String?)] = [
            (account, visionKey),
            ("DEEPSEEK_API_KEY", visionMode == .deepSeek ? nil : deepSeekKey),
            ("DASHSCOPE_API_KEY", visionMode == .dashScope ? nil : dashScopeKey),
            ("VIVIC_VOICE_KEY", voiceKey),
        ]
        for (name, value) in keys {
            guard let key = value?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { continue }
            guard saveKey(key, name) else { return false }
            AppState.keyPresence.clear()
        }

        provider = visionMode.rawValue
        model = visionMode == .gateway && !cleanModel.isEmpty ? cleanModel : visionMode.provider.defaultModel
        if visionMode == .gateway { openaiCompatibleBaseURL = cleanVisionURL }
        vivicVoiceURL = cleanVoiceURL.isEmpty ? "wss://edsionc.top/duplex/v1/realtime" : cleanVoiceURL
        if let voiceProvider { liveProvider = LiveProviders.forApp(voiceProvider) }
        let realtimeChanged = self.qwenRealtimeEnabled != qwenRealtimeEnabled
        self.qwenRealtimeEnabled = qwenRealtimeEnabled
        self.listenFallbackActive = false
        if realtimeChanged && cloudListenActive { endLive(notify: true) }
        driveConsent = true
        mode = .drive
        onboarded = true
        // Explicit Save & Connect acknowledges data routing to the configured endpoints.
        consent.accept(recipients(includeLive: true))
        needsDisclosure = false
        if brain.running {
            brainSettingsChanged()
        } else {
            connect()
        }
        return true
    }

    /// True when the user still needs to fill in the Vision URL or API Key.
    var needsSimpleSetup: Bool {
        if provider == "DeepSeek" { return !keyIsSaved("DEEPSEEK_API_KEY") }
        if provider == "DashScope" { return !keyIsSaved("DASHSCOPE_API_KEY") }
        if provider == "OpenAI-Compatible" {
            let urlEmpty = openaiCompatibleBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let keyMissing = !keyIsSaved("OPENAI_COMPATIBLE_API_KEY")
            return urlEmpty || keyMissing
        }
        return missingKey != nil
    }

    /// No session can open (the brain did not start, for example after a
    /// mode change reconnected Live): Live turns off and closes the mic
    /// instead of showing Listening with audio going nowhere.
    private func endLiveWithoutSession() {
        guard live else { return }
        endLive(notify: false)
        overlay.model.showError("No brain to talk to: Live is off")
    }

    /// A key or the model changed: restart the brain we started so it picks them up.
    func brainSettingsChanged() {
        switch BrainLaunch.settingsChange(brainRunning: brain.running, sessionOpen: session != nil) {
        case .nothing:
            return
        case .reconnect:
            connect()  // re-apply the effective mode (Demo = dry run)
        case .restart:
            DispatchQueue.global().async { [self] in
                brain.stop()
                DispatchQueue.main.async { self.connect() }
            }
        }
    }

    /// Applies a provider or model change; replaced in tests to count calls.
    lazy var applyBrainSettings: () -> Void = { [unowned self] in self.brainSettingsChanged() }

    /// Onboarding's model cards. On Run onboarding again while connected, the
    /// running brain and session switch to the new model at once, so frames
    /// never keep going to the old company while the menu bar names the new
    /// one; on a first run nothing is connected yet and nothing else happens.
    /// ChatGPT plan restarts through `setUseChatGPTPlan`.
    func chooseModel(_ name: String) {
        if name == ChatGPTPlan.providerName { setUseChatGPTPlan(true); return }
        guard provider != name else { return }
        if name == "Demo" {
            useDemoModel()
        } else {
            provider = name
            model = BrainLaunch.provider(named: name).defaultModel
        }
        applyBrainSettings()
    }

    func failPending(_ why: String) {
        pendingText.removeAll()
        if demo == .running {
            demo = .failed(why)
            forcedMode = nil  // the next session uses the mode the user picked
        }
    }

    func openSession(at url: URL) {
        session?.close()
        var cfg = SessionConfig()
        cfg.brainURL = url
        cfg.mode = effectiveMode
        cfg.driveConsent = driveConsent
        cfg.captureMode = captureMode
        cfg.targetApp = captureMode == .app ? sharedApp : nil  // Private mode: input and capture stay in that app
        cfg.confirmations = confirmRisky
        cfg.confirmCountdown = Double(countdown)
        cfg.captureEnabled = disclosureAccepted
        cfg.pointerTolerance = pointerTolerance
        cfg.capture.includeOwnWindows = letModelSeeFreefall
        cfg.capture.maxEdge = 1024
        cfg.capture.jpegQuality = 0.62
        overlay.setVisibleToCapture(letModelSeeFreefall)
        cfg.drawingsVisible = drawingsVisible
        overlay.drawing.setVisibleToModel(drawingsVisible)
        cfg.speakLive = liveVoice
        cfg.speech = speechSettings
        // Read only when the cloud voice is picked; it stays in this process.
        cfg.speechKey = { KeychainStore.read(account: "OPENAI_API_KEY") }
        if quietSessions {
            cfg.captureEnabled = false
            cfg.blankFrames = true
            cfg.inputTap = false
            cfg.flyToTargets = false
            cfg.speakLive = false
            cfg.speech = nil  // silent: no spoken `say`, no Keychain read for a cloud voice
            cfg.speechKey = { nil }
        }
        let s = ClientSession(config: cfg, overlay: overlay)
        s.events.connected = { [weak self, weak s] created in
            guard let self, let s, self.session === s else { return }
            self.status = .connected
            self.brainSession = created.session
            self.brainReportsVoiceLocal = created.voice_local
            self.rememberedTaskIDs.removeAll()
            self.sendMemory()  // before any queued request, so its plan gets it
            let queued = self.pendingText
            self.pendingText.removeAll()
            queued.forEach { self.session?.sendText($0.text, replay: $0.replay) }
            // Reconnect the same backend. Never fall back from ASR to Vivic Live.
            if self.live {
                if self.voiceStaysLocal {
                    self.endLive(notify: false)
                } else if self.cloudListenActive {
                    s.startLive(provider: self.activeListenProvider)
                } else {
                    s.startLive(provider: LiveProviders.forApp(self.liveProvider))
                }
            }
        }
        s.events.disconnected = { [weak self, weak s] why in
            // A session we closed on purpose (reconnect, demo) reports late; ignore it.
            guard let self, let s, self.session === s else { return }
            self.status = .unreachable(why)
            self.failPending(why)
            if self.live { self.endLive(notify: false) }
        }
        s.events.liveState = { [weak self, weak s] l in
            guard let self, let s, self.session === s else { return }
            self.handleLiveState(l, startLive: { s.startLive(provider: $0) })
        }
        s.events.say = { [weak self] text in
            self?.demoSaid = text
            self?.showAnswer(text)
        }
        s.events.label = { [weak self] l in self?.label = BuddyState(label: l.label) }
        s.events.task = { [weak self] t in self?.taskUpdated(t) }
        s.events.commandDone = { [weak self] c, out in
            if c.line.hasPrefix("type ") { self?.insertFinished(ok: out.ok, dryRun: c.mode == InputMode.dryRun.rawValue) }
            self?.commandDone(c, out)
        }
        s.events.error = { [weak self] e in
            if e.code == "insert" || e.code == "bad_event" { self?.insertFinished(ok: false, dryRun: false) }
        }
        s.events.clock = { [weak self] c in self?.clock(c) }
        s.events.queueUpdated = { [weak self] q in
            guard let self else { return }
            self.liveQueueSeq = q.seq
            self.liveQueueItems = q.items.compactMap(LiveQueueItem.init(json:))
            self.liveQueueHistory = (q.history ?? []).compactMap(LiveQueueItem.init(json:))
            self.syncMarginTasksToOverlay()
        }
        s.events.hubUpdated = { [weak self] h in
            guard let self else { return }
            self.hubItems = h.items.compactMap(StagedHubItem.init(json:))
            self.hubGroups = h.groups ?? []
        }
        s.events.liveCard = { [weak self] card in
            self?.latestLiveCard = card
        }
        s.events.log = { NSLog("VivicDive: %@", $0) }
        status = .connecting
        session = s
        s.start()
    }

    /// `replay`: History's "Replay in Dry-run". The title may have been written
    /// by the model or the Live model, so the brain starts it as a model task
    /// (origin "model") and it never becomes a remembered task or preference.
    func ask(_ text: String, replay: Bool = false) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if let session, status == .connected, disclosureAccepted {
            session.sendText(t, replay: replay)  // also resumes input after a stop
        } else {
            // Sent once the session is up (the brain may take a few seconds to start).
            pendingText.append(PendingText(text: t, replay: replay))
            if status != .connecting { connect() }
        }
        draft = ""
    }

    // MARK: - First-run dry run

    var demoSaid = ""
    var demoTaskID: String?

    /// Onboarding's "Use the Demo model": the scripted model, no key, no network.
    func useDemoModel() {
        provider = "Demo"
        model = BrainLaunch.provider(named: "Demo").defaultModel
    }

    /// A safe first run: a dry-run session (nothing is posted to any app) with
    /// the picked model, or the scripted Demo model when no key is set.
    func runDemo() {
        if let missing = missingKey {
            demo = .failed(missing + " Or go back and pick the Demo model.")
            return
        }
        demo = .running
        demoInstant = false
        demoSaid = ""
        demoTaskID = nil
        forcedMode = .dryRun
        pendingText = ["Find the most obvious button on screen and say what it does. Dry run: do not change anything."]
        connect()
    }

    /// The first value moment, before any key: an instant command in a dry
    /// run. The brain matches "scroll down" before any model call, so it
    /// works with no model key and makes no network call.
    var demoInstant = false
    static let instantDemoText = "scroll down"

    func runInstantDemo() {
        demo = .running
        demoInstant = true
        demoSaid = ""
        demoTaskID = nil
        forcedMode = .dryRun
        pendingText = [PendingText(text: Self.instantDemoText)]
        connect()
    }

    /// Called from task updates; finishes the demo and returns to the chosen mode.
    func demoProgress(_ t: TaskUpdated) {
        guard demo == .running else { return }
        if demoTaskID == nil { demoTaskID = t.task_id }
        guard t.task_id == demoTaskID, t.state == "done" || t.state == "stopped" else { return }
        let key = TaskBook.run(session: brainSession, task: t.task_id)
        let planned = tasks.first { $0.run == key }?.steps.count ?? 0
        demo = t.state == "done" ? .done(planned: planned, said: demoSaid)
            : .failed(t.notes?.last ?? "The dry run stopped before it finished.")
        forcedMode = nil
        connect()
    }

    func stop() {
        pendingText.removeAll()  // a request still waiting for the brain is dropped too
        session?.userStop()
    }

    // MARK: - Live

    func handleLiveState(_ l: LiveState, startLive: (String) -> Void) {
        let pName = l.provider ?? ""
        let isListen = pName == Self.cloudListenProvider
            || pName == "cloud-listen:asr"
            || pName == LiveProviders.qwenRealtime
        // Ignore the previous provider's stop acknowledgement during a switch.
        if live, l.provider != nil, isListen != cloudListenActive { return }
        let errText = l.error?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let err = errText, !err.isEmpty {
            let canAutoFallback = !l.on
                && live
                && cloudListenActive
                && qwenRealtimeEnabled
                && !listenFallbackActive
                && pName == LiveProviders.qwenRealtime
                && keyIsSaved("DEEPSEEK_API_KEY")
            if canAutoFallback {
                listenFallbackActive = true
                mic.stop()
                liveDetail = "千问实时已断开，已自动切回 DeepSeek 标准持续监听"
                startLive(Self.cloudListenProvider)
                return
            }
            liveDetail = err
            if !l.on && live { endLive(notify: false, keepError: true) }
        } else if l.on {
            if cloudListenActive {
                startCloudMic()
            } else if live {
                liveDetail = "已连接 · 直接说话，随时打断"
            }
        } else {
            if live { endLive(notify: false) } else { liveDetail = nil }
        }
    }

    func setCloudListen(_ on: Bool) {
        guard on != cloudListenActive else { return }
        guard on else { endLive(notify: true); return }
        if qwenRealtimeEnabled {
            guard keyIsSaved("DASHSCOPE_API_KEY") else {
                liveDetail = "请先在「连接设置」填入阿里云百炼 API Key（用于千问极速实时档）"
                return
            }
        } else {
            guard keyIsSaved("DEEPSEEK_API_KEY") else {
                liveDetail = "请先在「连接设置」填入 DeepSeek API Key（用于云端语音识别）"
                return
            }
        }
        guard !voiceStaysLocal else {
            liveDetail = "当前连接不允许使用云端语音识别"
            return
        }
        guard disclosureAccepted else { needsDisclosure = true; showDisclosure(); return }
        if live { endLive(notify: true) }
        listenFallbackActive = false
        cloudListenActive = true
        live = true
        liveDetail = qwenRealtimeEnabled ? "正在连接千问极速实时流…" : "正在连接 DeepSeek 语音识别…"
        if let session, status == .connected {
            session.startLive(provider: activeListenProvider)
        } else if status != .connecting {
            connect()
        }
    }

    /// Wait for the brain's live.state acknowledgement before opening the plain
    /// microphone. Voice processing would duck the user's music.
    private func startCloudMic() {
        mic.onLevel = { [weak self] lv in DispatchQueue.main.async { self?.overlay.model.setMicLevel(lv) } }
        mic.onChunk = { [weak self] c in
            guard let self, self.live, self.cloudListenActive else { return }
            self.audioSeq &+= 1
            self.session?.sendAudio(c, seq: self.audioSeq)
        }
        mic.deviceID = chosenMicrophone
        do {
            try mic.start()
        } catch {
            liveDetail = "麦克风不可用，请在系统设置中开启权限"
            endLive(notify: true, keepError: true)
            return
        }
        liveDetail = listenFallbackActive
            ? "千问实时已断开，已自动切回 DeepSeek 标准持续监听"
            : (qwenRealtimeEnabled
               ? "千问极速实时聆听中 · 随时说话或喊停"
               : "DeepSeek 持续聆听中 · 随时喊停或改口")
        overlay.model.set(state: .listening)
        overlay.model.setAura(phase: .listening, intensity: 0.55)
    }

    func setLive(_ on: Bool) {
        if on == cloudLiveActive { return }
        if !on { wantsLive = false; endLive(notify: true); return }
        // Live streams the mic to its model: refused while the voice stays on
        // this Mac (the brain refuses it too), before asking for any consent.
        if voiceStaysLocal {
            wantsLive = false
            overlay.model.showError("Voice stays on this Mac: Live is off")
            return
        }
        // Never tear down a working DeepSeek listener for an unconfigured Vivic Live connection.
        let liveSpec = LiveProviders.forApp(liveProvider)
        let vendor = liveSpec.split(separator: ":").first?.lowercased() ?? ""
        if ["vivic", "vivic-live", "duplex-live"].contains(vendor), !keyIsSaved("VIVIC_VOICE_KEY") {
            let host = URL(string: vivicVoiceURL)?.host ?? ""
            if cloudListenActive || host.isEmpty || !Disclosure.isLoopback(host: host) {
                liveDetail = "请先在「连接设置」填入 Vivic Live 语音密钥"
                return
            }
        }
        // The Live model's company must be in what the user accepted; if it
        // is new, ask first (accepting turns Live on). No audio or frame before.
        guard consent.covers(recipients(includeLive: true)) else {
            wantsLive = true
            needsDisclosure = true
            showDisclosure()
            return
        }
        if cloudListenActive { endLive(notify: true) }
        // Dive needs only the microphone. Do not start its speaker or duck other audio.
        if liveSpec != LiveProviders.vivicDive, let activeSession = session {
            let engine = activeSession.duplexAudio
            engine.deviceID = chosenMicrophone
            engine.onMicLevel = { [weak self] lv in DispatchQueue.main.async { self?.overlay.model.setMicLevel(lv) } }
            engine.onMicChunk = { [weak self] c in
                guard let self, self.live else { return }
                self.audioSeq &+= 1
                self.session?.sendAudio(c, seq: self.audioSeq)
            }
            do { try engine.start(enableMic: true, enableVPIO: true) } catch {
                overlay.model.showError("Microphone unavailable")
                return
            }
        } else {
            mic.onLevel = { [weak self] lv in DispatchQueue.main.async { self?.overlay.model.setMicLevel(lv) } }
            mic.onChunk = { [weak self] c in
                guard let self, self.live else { return }
                self.audioSeq &+= 1
                self.session?.sendAudio(c, seq: self.audioSeq)
            }
            mic.deviceID = chosenMicrophone
            do { try mic.start() } catch {
                overlay.model.showError("Microphone unavailable")
                return
            }
        }
        live = true
        liveDetail = "正在连接全双工语音…"
        if let session, status == .connected { session.startLive(provider: LiveProviders.forApp(liveProvider)) } else if status != .connecting { connect() }
        overlay.model.set(state: .listening)
        overlay.model.setAura(phase: .listening, intensity: 0.65)
    }

    func endLive(notify: Bool, keepError: Bool = false) {
        guard live || cloudListenActive else { return }
        live = false
        cloudListenActive = false
        listenFallbackActive = false
        if !keepError { liveDetail = nil }
        mic.stop()
        session?.duplexAudio.stop()  // release voice processing before switching to the plain mic
        if notify { session?.stopLive() }
        overlay.model.setMicLevel(0)
        overlay.model.set(state: .idle)
        overlay.model.setAura(phase: .idle, intensity: 0)
    }

    // MARK: - Vivic Dive Queue, Hub & Aura Actions

    func enqueueTask(_ title: String, urgent: Bool = false, hubItemIDs: [String]? = nil) {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if let s = session, status == .connected, disclosureAccepted {
            s.sendQueueAdd(title: clean, priority: urgent ? "urgent" : "normal", insertFront: urgent, hubItemIDs: hubItemIDs)
        } else {
            ask(clean)
        }
    }

    func cancelQueuedTask(_ taskID: Int) {
        session?.sendQueueCancel(taskID: taskID)
    }

    func cancelAllQueuedTasks(includeActive: Bool = true) {
        session?.sendQueueCancel(all: true, includeActive: includeActive)
    }

    func promoteQueuedTask(_ taskID: Int) {
        session?.sendQueuePromote(taskID: taskID)
    }

    func syncMarginTasksToOverlay() {
        var out: [MarginTaskSketch] = []
        if !liveQueueItems.isEmpty || !liveQueueHistory.isEmpty {
            if let done = liveQueueHistory.first(where: { $0.status == "done" }) {
                out.append(done.toMarginSketch())
            }
            out.append(contentsOf: liveQueueItems.map { $0.toMarginSketch() })
            if let cancelled = liveQueueHistory.first(where: { $0.status == "cancelled" }) {
                out.append(cancelled.toMarginSketch())
            }
        } else if let cur = current {
            let note = cur.steps.last?.text
            out.append(MarginTaskSketch(id: abs(cur.id.hashValue % 10000), title: cur.title, kind: .active, note: note))
        }
        overlay.model.marginTasks = out
    }

    func previewScreenAura() {
        let prev = auraIntensity == .off ? AuraIntensity.standard : auraIntensity
        overlay.model.auraSetting = prev
        overlay.model.setAura(phase: .listening, intensity: 0.72, holdSeconds: 1.3)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
            self?.overlay.model.setAura(phase: .thinking, intensity: 0.85, holdSeconds: 1.4)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.3) { [weak self] in
            let pt = NSScreen.main.map { CGPoint(x: $0.frame.midX + 180, y: $0.frame.midY - 120) }
            self?.overlay.model.setAura(phase: .acting, intensity: 0.92, focus: pt, holdSeconds: 1.5)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.7) { [weak self] in
            guard let self else { return }
            self.overlay.model.auraSetting = self.auraIntensity
            if !self.live { self.overlay.model.setAura(phase: .idle, intensity: 0) }
        }
    }

    func stageFilesIntoHub(_ urls: [URL], group: String? = nil) {
        let payloads: [[String: JSONValue]] = urls.map { u in
            var obj: [String: JSONValue] = ["path": .string(u.path), "title": .string(u.lastPathComponent)]
            if let g = group, !g.isEmpty { obj["group"] = .string(g) }
            return obj
        }
        guard !payloads.isEmpty else { return }
        if let s = session, status == .connected {
            s.sendHubSync(action: "stage", items: payloads)
        } else {
            // Immediate optimistic local display even before Brain connects
            for (idx, u) in urls.enumerated() {
                let ext = u.pathExtension.lowercased()
                let isImg = ["png", "jpg", "jpeg", "webp", "heic", "gif"].contains(ext)
                let size = (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0
                let item = StagedHubItem(id: "h\(hubItems.count + idx + 1)", kind: isImg ? "image" : "file",
                                         title: u.lastPathComponent, group: group ?? "默认", path: u.path, sizeBytes: size)
                if !hubItems.contains(where: { $0.path == u.path }) { hubItems.insert(item, at: 0) }
            }
        }
    }

    func stageTextIntoHub(_ text: String, title: String? = nil, group: String? = nil) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        var obj: [String: JSONValue] = ["text": .string(clean)]
        if let title, !title.isEmpty { obj["title"] = .string(title) }
        if let group, !group.isEmpty { obj["group"] = .string(group) }
        if let s = session, status == .connected {
            s.sendHubSync(action: "stage", items: [obj])
        } else {
            let item = StagedHubItem(id: "h\(hubItems.count + 1)", kind: clean.hasPrefix("http") ? "url" : "text",
                                     title: title ?? String(clean.prefix(36)), group: group ?? "默认", textPreview: clean,
                                     sizeBytes: clean.utf8.count)
            hubItems.insert(item, at: 0)
        }
    }

    func stageClipboardIntoHub() {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            stageFilesIntoHub(urls)
            return
        }
        if let text = pb.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            stageTextIntoHub(text)
        }
    }

    func importDroppedProviders(_ providers: [NSItemProvider], group: String? = nil) {
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { [weak self] item, _ in
                    let url: URL? = {
                        if let d = item as? Data { return URL(dataRepresentation: d, relativeTo: nil) }
                        if let u = item as? URL { return u }
                        if let s = item as? String { return URL(string: s) }
                        return nil
                    }()
                    guard let fileURL = url, fileURL.isFileURL else { return }
                    DispatchQueue.main.async { self?.stageFilesIntoHub([fileURL], group: group) }
                }
            } else if p.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                p.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] data, _ in
                    guard let data, !data.isEmpty else { return }
                    let dir = FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent(".vivicdive/hub/staged", isDirectory: true)
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                    let fileURL = dir.appendingPathComponent("drop_\(UUID().uuidString.prefix(8)).png")
                    if let img = NSImage(data: data),
                       let tiff = img.tiffRepresentation,
                       let rep = NSBitmapImageRep(data: tiff),
                       let png = rep.representation(using: .png, properties: [:]) {
                        try? png.write(to: fileURL)
                    } else {
                        try? data.write(to: fileURL)
                    }
                    DispatchQueue.main.async { self?.stageFilesIntoHub([fileURL], group: group) }
                }
            } else if p.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                p.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { [weak self] item, _ in
                    let urlStr: String? = {
                        if let u = item as? URL { return u.absoluteString }
                        if let d = item as? Data { return URL(dataRepresentation: d, relativeTo: nil)?.absoluteString }
                        if let s = item as? String { return s }
                        return nil
                    }()
                    guard let urlStr, !urlStr.isEmpty else { return }
                    DispatchQueue.main.async { self?.stageTextIntoHub(urlStr, group: group) }
                }
            } else if p.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier) {
                p.loadItem(forTypeIdentifier: UTType.utf8PlainText.identifier, options: nil) { [weak self] item, _ in
                    let str: String? = {
                        if let s = item as? String { return s }
                        if let d = item as? Data { return String(data: d, encoding: .utf8) }
                        return nil
                    }()
                    guard let text = str else { return }
                    DispatchQueue.main.async { self?.stageTextIntoHub(text, group: group) }
                }
            }
        }
    }

    func removeHubItems(_ ids: [String]) {
        hubItems.removeAll { ids.contains($0.id) }
        session?.sendHubSync(action: "remove", itemIDs: ids)
    }

    func clearHub(group: String? = nil) {
        if let g = group { hubItems.removeAll { $0.group == g } } else { hubItems.removeAll() }
        session?.sendHubSync(action: "clear", group: group)
    }

    func copyHubItemsToClipboard(_ items: [StagedHubItem], stripExif: Bool = false) {
        let paths = items.compactMap(\.path)
        if !paths.isEmpty {
            _ = HubActionBridge.perform(HubAction(action: "copy_files", paths: paths, text: nil, strip_exif: stripExif, item_ids: items.map(\.id)))
            return
        }
        let texts = items.compactMap(\.textPreview).joined(separator: "\n")
        if !texts.isEmpty {
            _ = HubActionBridge.perform(HubAction(action: "copy_text", paths: nil, text: texts, strip_exif: nil, item_ids: items.map(\.id)))
        }
    }

    func startListening() {
        session?.stopSpeaking()
        setCloudListen(!cloudListenActive)
    }

    /// Key-down toggles continuous listening. Key-up never ends a recording.
    func handleTalkKeyUp() {}

    func stopListening() {
        setCloudListen(false)
    }

    // MARK: - Companion: microphone, answer, memory

    /// The saved microphone when it is connected; nil = system default.
    var chosenMicrophone: UInt32? {
        guard companion.microphoneUID != nil else { return nil }
        return MicrophoneChoice.resolve(uid: companion.microphoneUID, in: microphones.inputDevices())?.id
    }

    func showAnswer(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, forcedMode == nil else { return }  // the first-run dry run shows its own result
        answer = t
        answerNote = nil
    }

    func copyAnswer() {
        guard let answer else { return }
        answerNote = AnswerActions.copy(answer, to: pasteboard) ? "Copied" : "Could not copy"
    }

    /// Type the answer into the focused field of the app the user was in.
    /// The brain runs it as a `type` command through the safety gate, in the
    /// current mode (Dry run only shows it). The popover closes first so
    /// focus goes back to that app.
    func insertAnswer(after delay: TimeInterval = 0.35) {
        guard let answer else { return }
        guard let session, status == .connected else {
            answerNote = "Not connected to the brain."
            return
        }
        NSApp.deactivate()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.session === session else { return }
            self.insertPending = session.insertAnswer(answer)
            self.answerNote = self.insertPending ? "Inserting" : "Nothing to insert"
        }
    }

    /// An Insert waits for its `type` command or for the brain's error.
    var insertPending = false

    func insertFinished(ok: Bool, dryRun: Bool) {
        guard insertPending else { return }
        insertPending = false
        answerNote = !ok ? "Insert did not run" : dryRun ? "Dry run: planned, nothing typed" : "Inserted"
    }

    /// Task ids of this session already in memory (ids restart per brain session).
    var rememberedTaskIDs = Set<String>()

    func remember(task: String) {
        memory.record(task: task)
        sendMemory()
    }

    /// The planner context for the brain: the memory when on, else "".
    var memoryContext: String { companion.memoryEnabled ? memory.context() : "" }

    func sendMemory() {
        guard status == .connected else { return }
        session?.setMemory(memoryContext)
    }

    func clearMemory() {
        try? memory.clear()
        sendMemory()
        objectWillChange.send()
    }

    // MARK: - Task bookkeeping

    func taskUpdated(_ t: TaskUpdated) {
        TaskBook.update(t, session: brainSession, mode: effectiveMode.rawValue, in: &tasks)
        // Task ids restart with each brain session; this set is cleared on connect.
        if MemoryPolicy.remembers(t, memoryOn: companion.memoryEnabled, firstRun: forcedMode != nil),
           rememberedTaskIDs.insert(t.task_id).inserted {
            remember(task: t.title)
        }
        HistoryStore.save(tasks, session: brainSession)
        syncMarginTasksToOverlay()
        demoProgress(t)
    }

    func commandDone(_ c: WireCommand, _ out: ExecOutcome) {
        var s = Step(id: c.cmd_id, line: c.line, text: Step.words(for: c.line), status: out.ok ? .done : .failed, ok: out.ok, via: out.via)
        if let w = confirmStarted.removeValue(forKey: c.cmd_id) { s.waitedMs = Date().timeIntervalSince(w) * 1000 }
        TaskBook.record(s, session: brainSession, in: &tasks)
        syncMarginTasksToOverlay()
    }

    func clock(_ c: ClockReport) {
        guard let (i, j) = TaskBook.stepIndex(cmd: c.cmd_id, session: brainSession, in: tasks) else { return }
        tasks[i].steps[j].see = c.obs
        tasks[i].steps[j].send = c.net
        tasks[i].steps[j].think = c.inf
        tasks[i].steps[j].act = c.disp
        tasks[i].steps[j].app = c.app
        tasks[i].steps[j].check = c.fb
        HistoryStore.save(tasks, session: brainSession)
    }
}

extension Step {
    /// Plain words for a command line ("click 712 116" -> "Clicked").
    static func words(for line: String) -> String {
        guard let c = CommandParser.parse(line)?.command else { return line }
        switch c {
        case .type(let t): return "Typed \"\(t)\""
        case .click: return "Clicked"
        case .double: return "Double-clicked"
        case .press(let k): return "Pressed \(k.joined(separator: "+"))"
        case .scroll: return "Scrolled"
        case .drag: return "Dragged"
        case .move: return "Moved"
        case .wait(let ms): return "Waited \(ms) ms"
        case .say(let t): return "Said \"\(t)\""
        case .done(let t): return t.isEmpty ? "Done" : t
        case .inspect: return "Looked closer"
        case .pressElement: return "Pressed"
        case .typeElement(_, let t): return "Typed \"\(t)\""
        case .focusElement: return "Focused"
        case .open(let name): return "Opened \(name)"
        case .pointAt(_, _, let l), .pointElement(_, let l): return l.isEmpty ? "Pointed" : "Pointed at \"\(l)\""
        case .draw(let d): return DrawWords.done(d)
        case .clearInk: return "Cleared the drawings"
        default: return line
        }
    }
}

enum HistoryStore {
    /// Off for `--self-test`: its dry run never reads or joins the user's history.
    static var enabled = true
    static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Freefall")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("history.json")
    }
    static func load() -> [TaskRecord] {
        guard enabled, let d = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([TaskRecord].self, from: d)) ?? []
    }
    static func save(_ t: [TaskRecord], session: String?) {
        guard enabled else { return }
        if let d = try? JSONEncoder().encode(TaskBook.retainingHistory(t, session: session)) { try? d.write(to: url, options: .atomic) }
    }
}

/// Permission checks; none of these prompt.
final class PermissionsModel: ObservableObject {
    @Published var screen = CGPreflightScreenCaptureAccess()
    @Published var accessibility = AXIsProcessTrusted()
    // Microphone state lives in MicrophonePermission (FreefallClient/Audio.swift).
    private var timer: Timer?

    func poll() {
        stopPolling()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }
    func stopPolling() {
        timer?.invalidate()
        timer = nil
    }
    func refresh() {
        screen = CGPreflightScreenCaptureAccess()
        accessibility = AXIsProcessTrusted()
    }
    /// Accessibility, Screen Recording and Microphone are all allowed (no prompt).
    static var allGranted: Bool {
        AXIsProcessTrusted() && CGPreflightScreenCaptureAccess()
            && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }
    static func open(_ pane: String) {
        // macOS lists an app under a privacy setting only after the app has asked for it.
        switch pane {
        case "Privacy_Microphone":
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
                return
            }
        case "Privacy_ScreenCapture":
            if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        case "Privacy_Accessibility":
            if !AXIsProcessTrusted() {
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            }
        default: break
        }
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(u) }
    }
}
