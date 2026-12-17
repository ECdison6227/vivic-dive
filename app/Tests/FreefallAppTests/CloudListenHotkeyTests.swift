import Foundation
import Testing
@testable import FreefallApp

@MainActor
@Test func missingVivicKeyKeepsCloudListening() {
    let state = onboardingState()
    state.cloudListenActive = true
    state.live = true
    state.keyIsSaved = { $0 != "VIVIC_VOICE_KEY" }
    for vendor in ["vivic", "vivic-live", "duplex-live"] {
        state.liveProvider = "\(vendor):duplex-live-1"
        state.vivicVoiceURL = "wss://voice.example.org/realtime"
        state.liveDetail = nil
        state.setLive(true)
        #expect(state.live && state.cloudListenActive)
        #expect(!state.cloudLiveActive)
        #expect(state.liveDetail?.contains("语音密钥") == true)
    }
}

@MainActor
@Test func talkHotkeyReleaseDoesNotStopCloudContinuousListening() {
    let state = onboardingState()
    state.keyIsSaved = { $0 == "DEEPSEEK_API_KEY" || $0 == "OPENAI_API_KEY" }
    state.consent.accept(state.recipients(includeLive: true))
    state.status = .connecting
    state.startListening()
    #expect(state.cloudListenActive && !state.mic.running)  // wait for acknowledgement
    #expect(AppState.cloudListenProvider == "deepseek-listen:asr")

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
@Test func missingDeepSeekKeyNeverStartsTheMicOrConnects() {
    let state = onboardingState()
    state.keyIsSaved = { $0 != "DEEPSEEK_API_KEY" }
    var starts = 0
    state.ensureBrain = { _, _ in starts += 1 }
    state.startListening()
    state.handleTalkKeyUp()
    #expect(state.liveDetail == "请先在「连接设置」填入 DeepSeek API Key（用于云端语音识别）")
    #expect(!state.live && !state.cloudListenActive && !state.mic.running)
    #expect(starts == 0 && state.mic.onChunk == nil)
}
