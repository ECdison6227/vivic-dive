import Foundation
import SwiftUI
import Testing
@testable import FreefallApp

@MainActor
@Test func reopenSelectsSettingsUntilSetupIsComplete() {
    let state = onboardingState()
    state.provider = "OpenAI-Compatible"
    state.openaiCompatibleBaseURL = "https://vision.example.org/v1"
    state.keyIsSaved = { _ in true }
    state.onboarded = false
    #expect(AppWindows.reopenWindow(for: state) == "settings")
    state.onboarded = true
    state.keyIsSaved = { _ in false }
    #expect(AppWindows.reopenWindow(for: state) == "settings")
    state.keyIsSaved = { _ in true }
    #expect(AppWindows.reopenWindow(for: state) == nil)
}

@MainActor
@Test func settingsFitShortScreensWithOptionalVoice() {
    _ = NSApplication.shared
    let state = onboardingState()
    state.live = true
    state.provider = "OpenAI-Compatible"
    let host = NSHostingController(rootView: SettingsView(state: state))
    let size = host.sizeThatFits(in: CGSize(width: 480, height: 900))
    #expect(size.width == 480)
    #expect(size.height <= 640 && size.height >= 420)
    #expect(host.sizeThatFits(in: CGSize(width: 480, height: 520)).height <= 520)
}

/// Settings kept in memory, so the test touches no file in ~/Library/Preferences.
private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    init() { super.init(suiteName: "freefall.tests.memory")! }
    override func object(forKey key: String) -> Any? { values[key] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func string(forKey key: String) -> String? { values[key] as? String }
}

/// Regression: `--shot onboarding-try` set the Demo model in the user's own
/// settings, so the real install kept planning without ever acting.
@Test func shotsNeverWriteTheUsersSettings() {
    let before = (AppState.store, HistoryStore.enabled)
    defer { (AppState.store, HistoryStore.enabled) = before }
    let marker = "shots-isolation-\(UUID().uuidString)"

    // A shot's own store is a named throwaway suite, never the standard settings.
    #expect(Shots.suite == "ai.freefall.app.shots")
    #expect(Shots.suite != Bundle.main.bundleIdentifier)

    Shots.isolateSettings(store: MemoryDefaults())
    #expect(AppState.store !== UserDefaults.standard)
    #expect(HistoryStore.enabled == false)

    // What a shot sets (provider Demo) lands in that store only.
    AppState.store.set("Demo", forKey: marker)
    #expect(AppState.store.string(forKey: marker) == "Demo")
    #expect(UserDefaults.standard.object(forKey: marker) == nil)
}

@MainActor
@Test func simpleSetupRequiresBailianKeyAndBrainCredentials() {
    let state = onboardingState()
    state.onboarded = true
    state.provider = "DashScope"
    state.keyIsSaved = { $0 == "DEEPSEEK_API_KEY" }
    #expect(AppWindows.reopenWindow(for: state) == "settings")
    state.keyIsSaved = { $0 == "DASHSCOPE_API_KEY" }
    #expect(AppWindows.reopenWindow(for: state) == nil)
    state.provider = "DeepSeek"
    #expect(state.needsSimpleSetup)
    state.keyIsSaved = { $0 == "DASHSCOPE_API_KEY" || $0 == "DEEPSEEK_API_KEY" }
    #expect(!state.needsSimpleSetup)
    state.provider = "OpenAI-Compatible"
    state.openaiCompatibleBaseURL = "https://vision.example.org/v1"
    #expect(state.needsSimpleSetup)
    state.keyIsSaved = { $0 == "DASHSCOPE_API_KEY" || $0 == "OPENAI_COMPATIBLE_API_KEY" }
    #expect(!state.needsSimpleSetup)
    state.openaiCompatibleBaseURL = "  "
    #expect(state.needsSimpleSetup)
}
