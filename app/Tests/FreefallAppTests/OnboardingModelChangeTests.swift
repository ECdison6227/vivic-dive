import Foundation
import FreefallCore
import Testing
@testable import FreefallApp

/// Regression: during Run onboarding again, picking Fully local or Demo
/// changed the setting but not the running brain, so frames kept going to the
/// old cloud company while the menu bar said they stayed on this Mac.

@Test func aChangeRestartsTheAppsBrainReconnectsAnOtherOneAndOnFirstRunDoesNothing() {
    #expect(BrainLaunch.settingsChange(brainRunning: true, sessionOpen: true) == .restart)
    #expect(BrainLaunch.settingsChange(brainRunning: true, sessionOpen: false) == .restart)
    #expect(BrainLaunch.settingsChange(brainRunning: false, sessionOpen: true) == .reconnect)
    #expect(BrainLaunch.settingsChange(brainRunning: false, sessionOpen: false) == .nothing)
}

@MainActor
@Test func pickingAModelInOnboardingAppliesItToTheRunningBrain() {
    let state = onboardingState()
    var applied = 0
    state.applyBrainSettings = { applied += 1 }

    state.chooseModel("Local")
    #expect(state.provider == "Local")
    #expect(state.model == BrainLaunch.provider(named: "Local").defaultModel)
    #expect(applied == 1)

    state.chooseModel("Demo")
    #expect(state.provider == "Demo")
    #expect(applied == 2)

    state.chooseModel("Anthropic")
    #expect(applied == 3)

    // The same provider again changes nothing and restarts nothing.
    state.chooseModel("Anthropic")
    #expect(applied == 3)
}

@MainActor
@Test func onFirstRunAModelChangeConnectsNothing() {
    let state = onboardingState()
    state.consent = Disclosure.Consent()  // first run: nothing accepted yet
    #expect(state.session == nil && !state.brain.running)

    state.chooseModel("Local")
    state.chooseModel("Demo")

    // Had it connected, the disclosure would have been asked for.
    #expect(state.session == nil)
    #expect(!state.needsDisclosure)
    #expect(state.status == .off)
    #expect(!state.brain.running)
}

@MainActor
@Test func spokenRepliesStayOffForUpgradingUsersAndKeepAnExplicitChoice() {
    let suite = "ai.freefall.app.voice-default-tests"
    guard let store = UserDefaults(suiteName: suite) else { return }
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    store.set("OpenAI", forKey: "provider")  // an install from before, never touched voice
    #expect(!AppState(store: store).voiceOn)
    store.set(true, forKey: "voiceOn")  // someone who turned it on keeps it
    #expect(AppState(store: store).voiceOn)
}

/// Vivic Live full-duplex speaks by default unless quietSessions is enabled;
/// other Live providers stay opt-in following Speak replies.
@MainActor
@Test func liveVoiceIsOptInLikeSpokenReplies() {
    let suite = "ai.freefall.app.live-voice-default-tests"
    guard let store = UserDefaults(suiteName: suite) else { return }
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    // Default Vivic Live full-duplex voice is enabled unless quietSessions is on.
    let vivic = AppState(store: store)
    #expect(vivic.liveVoice)
    vivic.quietSessions = true
    #expect(!vivic.liveVoice)

    // Non-Vivic live providers follow voiceOn opt-in.
    store.removePersistentDomain(forName: suite)
    store.set("gemini-live:gemini-4-live", forKey: "liveProvider")
    #expect(!AppState(store: store).liveVoice)
    store.set(true, forKey: "voiceOn")
    let on = AppState(store: store)
    #expect(on.liveVoice)
    on.quietSessions = true
    #expect(!on.liveVoice)
}

@MainActor
@Test func vivicDiveKeepsTextOnlySelectionEvenWithSpokenRepliesEnabled() {
    let suite = "ai.freefall.app.vivic-dive-tests"
    let store = UserDefaults(suiteName: suite)!
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    let state = AppState(store: store)
    state.voiceOn = true
    state.liveProvider = LiveProviders.vivicDive
    #expect(!state.liveVoice)
    let restored = AppState(store: state.defaults)
    #expect(restored.liveProvider == "vivic:vivic-live-dive")
    #expect(!restored.liveVoice)
    restored.liveProvider = LiveProviders.vivicDefault
    #expect(restored.liveVoice)
}

/// Tests run in parallel: each passes its own store, and the global
/// `AppState.store` is neither read nor written by that state.
@MainActor
@Test func anInjectedStoreIsTheOnlyOneTheStateReadsAndWrites() {
    let suite = "ai.freefall.app.injected-store-tests"
    guard let store = UserDefaults(suiteName: suite) else { return }
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    let marker = "injected-\(UUID().uuidString)"
    store.set(marker, forKey: "brainURL")
    let state = AppState(store: store)
    #expect(state.brainURL == marker)
    state.model = marker
    #expect(store.string(forKey: "model") == marker)
    #expect(AppState.store.string(forKey: "model") != marker)
}

@Test func demoLineDoesNotPromiseNothingLeavesTheMac() {
    #expect(OnboardingView.demoLine.hasPrefix("Demo runs on this Mac and never acts."))
    #expect(!OnboardingView.demoLine.contains("Nothing leaves"))
}

@MainActor
@Test func singleDeepSeekKeySavesAndReopensWithDriveAndTextOnlyLive() {
    let state = onboardingState()
    var writes: [String] = []
    state.keyIsSaved = { writes.contains($0) }
    state.saveKey = { value, account in
        #expect(value == "shared")
        writes.append(account)
        return true
    }
    state.ensureBrain = { _, _ in }
    state.driveConsent = false
    state.mode = .background
    let ok = state.saveSimpleConnection(visionURL: "", visionModel: "qwen4-max", visionKey: " shared ",
                                        voiceURL: "", voiceKey: nil, voiceProvider: LiveProviders.vivicDive,
                                        visionMode: .deepSeek)
    #expect(ok && writes == ["DEEPSEEK_API_KEY"])
    #expect(state.provider == "DeepSeek" && state.providerSpec == "deepseek:deepseek-flash")
    #expect(state.driveConsent && state.mode == .drive && state.disclosureAccepted)
    #expect(!state.needsSimpleSetup && state.onboarded)
    #expect(!state.liveVoice && state.liveProvider == LiveProviders.vivicDive)
    let restored = AppState(store: state.defaults)
    restored.keyIsSaved = state.keyIsSaved
    #expect(restored.providerSpec == "deepseek:deepseek-flash" && !restored.needsSimpleSetup)
    #expect(restored.brainArguments == ["--stt", "deepseek:asr"])
}

@MainActor
@Test func gatewayAndDeepSeekKeysReachTheBrainIndependently() {
    let state = onboardingState()
    var stored: [String: String] = [:]
    state.keyIsSaved = { stored[$0] != nil }
    state.saveKey = { stored[$1] = $0; return true }
    state.brainKeys = { accounts in stored.filter { accounts.contains($0.key) } }
    state.ensureBrain = { _, _ in }
    let ok = state.saveSimpleConnection(visionURL: " https://vision.example.org/v1 ", visionModel: "", visionKey: "vision",
                                        voiceURL: "", voiceKey: nil, visionMode: .gateway, deepSeekKey: "listen")
    #expect(ok && state.provider == "OpenAI-Compatible" && state.model == "qwen4-max")
    #expect(state.openaiCompatibleBaseURL == "https://vision.example.org/v1")
    let env = BrainLaunch.childEnvironment(base: [:], keys: state.brainKeys(state.keyAccountsForBrain))
    #expect(env["OPENAI_COMPATIBLE_API_KEY"] == "vision")
    #expect(env["DEEPSEEK_API_KEY"] == "listen")
    #expect(state.disclosureAccepted && state.shownRecipients.contains("DeepSeek"))
    #expect(!state.needsSimpleSetup)
    stored["DEEPSEEK_API_KEY"] = nil
    #expect(!state.needsSimpleSetup)  // text remains available
}
