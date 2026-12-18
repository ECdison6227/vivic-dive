import Foundation
import Testing
@testable import FreefallApp
@testable import FreefallCore

@MainActor
@Test func vivicVendorsAreRemovedFromAppLiveProviders() {
    for vendor in ["vivic", "vivic-live", "duplex-live"] {
        #expect(!LiveProviders.appVendors.contains(vendor))
        #expect(LiveProviders.forApp("\(vendor):duplex-live-1") == LiveProviders.qwenRealtime)
    }
    #expect(LiveProviders.appDefault == LiveProviders.qwenRealtime)
}

@MainActor
@Test func talkHotkeyReleaseDoesNotStopCloudContinuousListening() {
    let state = onboardingState()
    state.keyIsSaved = { $0 == "DASHSCOPE_API_KEY" || $0 == "OPENAI_API_KEY" }
    state.consent.accept(state.recipients(includeLive: true))
    state.status = .connecting
    state.startListening()
    #expect(state.cloudListenActive && !state.mic.running)  // wait for acknowledgement
    #expect(AppState.cloudListenProvider == LiveProviders.qwenRealtime)

    // Releasing the key must keep the listener on even when an OpenAI key exists.
    state.handleTalkKeyUp()
    #expect(state.cloudListenActive)
    #expect(state.live)

    // Calling stopListening directly (e.g., mic button toggle off) still stops it cleanly.
    state.stopListening()
    #expect(!state.cloudListenActive)
    #expect(!state.live)

    // Releasing the talk shortcut after toggling OFF must stay a clean no-op (never restart or error).
    state.handleTalkKeyUp()
    #expect(!state.cloudListenActive)
    #expect(!state.live)
    #expect(!state.mic.running)
}

@MainActor
@Test func missingDashScopeKeyNeverStartsTheMicOrConnects() {
    let state = onboardingState()
    state.keyIsSaved = { $0 != "DASHSCOPE_API_KEY" }
    var starts = 0
    state.ensureBrain = { _, _ in starts += 1 }
    state.startListening()
    state.handleTalkKeyUp()
    #expect(state.liveDetail == "请先在「连接设置」填入阿里云百炼 API Key")
    #expect(!state.live && !state.cloudListenActive && !state.mic.running)
    #expect(starts == 0 && state.mic.onChunk == nil)
}
