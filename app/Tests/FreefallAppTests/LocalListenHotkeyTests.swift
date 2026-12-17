import Foundation
import Testing
@testable import FreefallApp

@MainActor
@Test func missingVivicKeyKeepsLocalListening() {
    let state = onboardingState()
    state.voiceLocal = false
    state.localListenActive = true
    state.live = true
    state.keyIsSaved = { $0 != "VIVIC_VOICE_KEY" }
    for vendor in ["vivic", "vivic-live", "duplex-live"] {
        state.liveProvider = "\(vendor):duplex-live-1"
        state.vivicVoiceURL = "wss://voice.example.org/realtime"
        state.liveDetail = nil
        state.setLive(true)
        #expect(state.live && state.localListenActive)
        #expect(!state.cloudLiveActive)
        #expect(state.liveDetail?.contains("语音密钥") == true)
    }
}

@MainActor
@Test func talkHotkeyReleaseDoesNotStopLocalContinuousListening() {
    let state = onboardingState()
    state.voiceLocal = false
    state.speechModel = ""
    state.localListenActive = true
    state.live = true

    // Pressing the talk shortcut toggles local continuous listening on; releasing must keep it on.
    state.handleTalkKeyUp()
    #expect(state.localListenActive)
    #expect(state.live)

    // Calling stopListening directly (e.g., mic button toggle off) still stops it cleanly.
    state.stopListening()
    #expect(!state.localListenActive)
    #expect(!state.live)

    // Releasing the talk shortcut after toggling OFF must stay a clean no-op (never restart or error).
    state.handleTalkKeyUp()
    #expect(!state.localListenActive)
    #expect(!state.live)
    #expect(!state.listening)
}
