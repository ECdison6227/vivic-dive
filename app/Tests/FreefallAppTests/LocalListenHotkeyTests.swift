import Foundation
import Testing
@testable import FreefallApp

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
