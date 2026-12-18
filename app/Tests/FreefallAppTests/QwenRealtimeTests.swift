import Foundation
import Testing
@testable import FreefallApp
@testable import FreefallClient
@testable import FreefallCore

@Suite("Qwen Realtime v0.9.0")
struct QwenRealtimeTests {
    @Test("LiveProviders allows qwen realtime vendors and defines canonical spec")
    func liveProvidersAllowQwen() {
        #expect(LiveProviders.qwenRealtime == "qwen:qwen3.8-omni-flash-realtime")
        #expect(LiveProviders.appVendors.contains("qwen"))
        #expect(LiveProviders.appVendors.contains("qwen-omni"))
        #expect(LiveProviders.appVendors.contains("dashscope"))
        #expect(LiveProviders.forApp(LiveProviders.qwenRealtime) == LiveProviders.qwenRealtime)
    }

    @Test("BrainLaunch maps Qwen realtime and DashScope vision to DASHSCOPE_API_KEY while preserving DeepSeek")
    func brainKeyAccountsPreserveDeepSeekAndDashScope() {
        let hybrid = BrainLaunch.brainKeyAccounts(
            provider: "DeepSeek",
            liveProvider: LiveProviders.vivicDefault,
            qwenRealtime: true
        )
        #expect(hybrid.contains("DEEPSEEK_API_KEY"))
        #expect(hybrid.contains("DASHSCOPE_API_KEY"))

        let singleKey = BrainLaunch.brainKeyAccounts(
            provider: "DashScope",
            liveProvider: LiveProviders.qwenRealtime,
            qwenRealtime: true
        )
        #expect(singleKey.contains("DASHSCOPE_API_KEY"))
        #expect(BrainLaunch.provider(named: "DashScope").defaultModel == "qwen4-max")
    }

    @Test("AXNode.isElectronOrWebBundle matches Arc and Electron apps without false-matching search or ArchiveUtility")
    func electronBundleClassification() {
        #expect(AXNode.isElectronOrWebBundle("com.electron.lark"))
        #expect(AXNode.isElectronOrWebBundle("com.bytedance.feishu"))
        #expect(AXNode.isElectronOrWebBundle("com.tencent.xinWeChat"))
        #expect(AXNode.isElectronOrWebBundle("company.thebrowser.browser"))
        #expect(AXNode.isElectronOrWebBundle("com.example.arc"))
        #expect(!AXNode.isElectronOrWebBundle("com.apple.archiveutility"))
        #expect(!AXNode.isElectronOrWebBundle("com.apple.SpotlightSearch"))
        #expect(!AXNode.isElectronOrWebBundle("com.apple.systempreferences"))
    }

    @MainActor
    @Test("AppState defaults to v0.8.0 DeepSeek listening and supports opt-in Qwen realtime hybrid with DeepSeek brain")
    func appStateHybridQwenAndDeepSeek() {
        let suite = "ai.freefall.tests.qwen.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(store: defaults)
        var savedKeys: [String: String] = [:]
        state.saveKey = { val, acct in savedKeys[acct] = val; return true }
        state.keyIsSaved = { acct in !(savedKeys[acct] ?? "").isEmpty }
        state.ensureBrain = { _, _ in }

        #expect(state.qwenRealtimeEnabled == false)
        #expect(state.activeListenProvider == AppState.cloudListenProvider)

        // Hybrid mode: DeepSeek visual brain + Qwen realtime fast mode
        let ok = state.saveSimpleConnection(
            visionURL: "",
            visionModel: "",
            visionKey: "ds-test-key",
            voiceURL: "",
            voiceKey: nil,
            visionMode: .deepSeek,
            deepSeekKey: nil,
            qwenRealtimeEnabled: true,
            dashScopeKey: "bailian-test-key"
        )
        #expect(ok)
        #expect(state.provider == "DeepSeek")
        #expect(state.qwenRealtimeEnabled == true)
        #expect(state.activeListenProvider == LiveProviders.qwenRealtime)
        #expect(savedKeys["DEEPSEEK_API_KEY"] == "ds-test-key")
        #expect(savedKeys["DASHSCOPE_API_KEY"] == "bailian-test-key")
        #expect(state.recipients(includeLive: false).contains("Alibaba Cloud"))
        #expect(state.recipients(includeLive: false).contains("DeepSeek"))
        #expect(state.keyAccountsForBrain.contains("DASHSCOPE_API_KEY"))
        #expect(state.keyAccountsForBrain.contains("DEEPSEEK_API_KEY"))
    }

    @MainActor
    @Test("AppState supports single-key Alibaba Cloud Bailian mode")
    func appStateSingleKeyDashScope() {
        let suite = "ai.freefall.tests.dashscope.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(store: defaults)
        var savedKeys: [String: String] = [:]
        state.saveKey = { val, acct in savedKeys[acct] = val; return true }
        state.keyIsSaved = { acct in !(savedKeys[acct] ?? "").isEmpty }
        state.ensureBrain = { _, _ in }

        let ok = state.saveSimpleConnection(
            visionURL: "",
            visionModel: "",
            visionKey: "bailian-only-key",
            voiceURL: "",
            voiceKey: nil,
            visionMode: .dashScope,
            qwenRealtimeEnabled: true
        )
        #expect(ok)
        #expect(state.provider == "DashScope")
        #expect(state.model == "qwen4-max")
        #expect(state.needsSimpleSetup == false)
        #expect(savedKeys["DASHSCOPE_API_KEY"] == "bailian-only-key")
        #expect(savedKeys["DEEPSEEK_API_KEY"] == nil)
    }

    @MainActor
    @Test("Toggling Qwen realtime in settings stops an active listener so UI never drifts from backend")
    func togglingQwenRealtimeStopsActiveListener() {
        let suite = "ai.freefall.tests.qwen.toggle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(store: defaults)
        var savedKeys: [String: String] = ["DEEPSEEK_API_KEY": "ds-key", "DASHSCOPE_API_KEY": "bs-key"]
        state.saveKey = { val, acct in savedKeys[acct] = val; return true }
        state.keyIsSaved = { acct in !(savedKeys[acct] ?? "").isEmpty }
        state.ensureBrain = { _, _ in }

        state.live = true
        state.cloudListenActive = true
        let ok = state.saveSimpleConnection(
            visionURL: "",
            visionModel: "",
            visionKey: nil,
            voiceURL: "",
            voiceKey: nil,
            visionMode: .deepSeek,
            qwenRealtimeEnabled: true
        )
        #expect(ok)
        #expect(state.qwenRealtimeEnabled == true)
        #expect(state.cloudListenActive == false)
        #expect(state.live == false)
    }

    @MainActor
    @Test("Qwen disconnect liveState automatically falls back to DeepSeek standard listener when key is saved")
    func fallbackSwitchesActiveListenProviderToDeepSeek() throws {
        let suite = "ai.freefall.tests.qwen.fallback.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(store: defaults)
        state.keyIsSaved = { $0 == "DEEPSEEK_API_KEY" || $0 == "DASHSCOPE_API_KEY" }
        state.qwenRealtimeEnabled = true
        state.live = true
        state.cloudListenActive = true
        #expect(state.activeListenProvider == LiveProviders.qwenRealtime)

        let drop = try JSONDecoder().decode(
            LiveState.self,
            from: Data(#"{"on":false,"provider":"qwen:qwen3.8-omni-flash-realtime","error":"千问实时连接已断开，请重试或在设置中切回标准档"}"#.utf8)
        )
        var restartedWith: String?
        state.handleLiveState(drop, startLive: { restartedWith = $0 })

        #expect(restartedWith == AppState.cloudListenProvider)
        #expect(state.listenFallbackActive == true)
        #expect(state.live == true)
        #expect(state.cloudListenActive == true)
        #expect(state.activeListenProvider == AppState.cloudListenProvider)
        #expect(state.liveDetail == "千问实时已断开，已自动切回 DeepSeek 标准持续监听")

        state.endLive(notify: false)
        #expect(state.listenFallbackActive == false)
        #expect(state.activeListenProvider == LiveProviders.qwenRealtime)
    }
}
