import Foundation
import Testing
@testable import FreefallApp
@testable import FreefallClient
@testable import FreefallCore

@Suite("Qwen Realtime Only v0.9.2")
struct QwenRealtimeTests {
    @Test("LiveProviders allows qwen realtime vendors, removes vivic live, and defaults to qwen realtime")
    func liveProvidersAllowQwen() {
        #expect(LiveProviders.qwenRealtime == "qwen:qwen3.8-omni-flash-realtime")
        #expect(LiveProviders.appDefault == LiveProviders.qwenRealtime)
        #expect(LiveProviders.appVendors.contains("qwen"))
        #expect(LiveProviders.appVendors.contains("qwen-omni"))
        #expect(LiveProviders.appVendors.contains("dashscope"))
        #expect(!LiveProviders.appVendors.contains("vivic"))
        #expect(!LiveProviders.appVendors.contains("vivic-live"))
        #expect(!LiveProviders.appVendors.contains("duplex-live"))
        #expect(LiveProviders.forApp(LiveProviders.qwenRealtime) == LiveProviders.qwenRealtime)
        #expect(LiveProviders.forApp("vivic:duplex-live-1") == LiveProviders.qwenRealtime)
    }

    @Test("BrainLaunch supplies DASHSCOPE_API_KEY for primary Qwen realtime alongside selected heavy brain")
    func brainKeyAccountsPreserveDeepSeekAndDashScope() {
        let hybrid = BrainLaunch.brainKeyAccounts(
            provider: "DeepSeek",
            liveProvider: LiveProviders.qwenRealtime
        )
        #expect(hybrid.contains("DEEPSEEK_API_KEY"))
        #expect(hybrid.contains("DASHSCOPE_API_KEY"))

        let gateway = BrainLaunch.brainKeyAccounts(
            provider: "OpenAI-Compatible",
            liveProvider: LiveProviders.qwenRealtime
        )
        #expect(gateway.contains("OPENAI_COMPATIBLE_API_KEY"))
        #expect(gateway.contains("DASHSCOPE_API_KEY"))

        let singleKey = BrainLaunch.brainKeyAccounts(
            provider: "DashScope",
            liveProvider: LiveProviders.qwenRealtime
        )
        #expect(singleKey.contains("DASHSCOPE_API_KEY"))
        #expect(!BrainLaunch.keyAccounts.contains("VIVIC_VOICE_KEY"))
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
    @Test("AppState defaults to single-key Bailian Qwen realtime + Qwen 4 Max and supports mixing DeepSeek heavy brain")
    func appStateSingleKeyAndDeepSeekHybrid() {
        let suite = "ai.freefall.tests.qwen.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(store: defaults)
        var savedKeys: [String: String] = [:]
        state.saveKey = { val, acct in savedKeys[acct] = val; return true }
        state.keyIsSaved = { acct in !(savedKeys[acct] ?? "").isEmpty }
        state.ensureBrain = { _, _ in }

        #expect(state.provider == "DashScope")
        #expect(state.model == "qwen4-max")
        #expect(state.activeListenProvider == LiveProviders.qwenRealtime)

        // Single-key Alibaba Cloud Bailian mode
        let okSingle = state.saveSimpleConnection(
            visionURL: "",
            visionModel: "",
            visionKey: nil,
            visionMode: .dashScope,
            dashScopeKey: "bailian-only-key"
        )
        #expect(okSingle)
        #expect(state.provider == "DashScope")
        #expect(state.model == "qwen4-max")
        #expect(state.needsSimpleSetup == false)
        #expect(savedKeys["DASHSCOPE_API_KEY"] == "bailian-only-key")
        #expect(savedKeys["DEEPSEEK_API_KEY"] == nil)

        // Hybrid mode: Qwen realtime front-end + DeepSeek heavy brain
        let okHybrid = state.saveSimpleConnection(
            visionURL: "",
            visionModel: "",
            visionKey: "ds-test-key",
            visionMode: .deepSeek,
            dashScopeKey: "bailian-only-key"
        )
        #expect(okHybrid)
        #expect(state.provider == "DeepSeek")
        #expect(state.model == "deepseek-flash")
        #expect(state.activeListenProvider == LiveProviders.qwenRealtime)
        #expect(savedKeys["DEEPSEEK_API_KEY"] == "ds-test-key")
        #expect(state.recipients(includeLive: false).contains("Alibaba Cloud"))
        #expect(state.recipients(includeLive: false).contains("DeepSeek"))
        #expect(state.keyAccountsForBrain.contains("DASHSCOPE_API_KEY"))
        #expect(state.keyAccountsForBrain.contains("DEEPSEEK_API_KEY"))

        // Custom Gateway mode: Qwen realtime front-end + OpenAI-Compatible heavy brain
        let okGateway = state.saveSimpleConnection(
            visionURL: "https://gateway.example.org/v1",
            visionModel: "custom-vision-v1",
            visionKey: "gw-test-key",
            visionMode: .gateway,
            dashScopeKey: "bailian-only-key"
        )
        #expect(okGateway)
        #expect(state.provider == "OpenAI-Compatible")
        #expect(state.model == "custom-vision-v1")
        #expect(state.openaiCompatibleBaseURL == "https://gateway.example.org/v1")
        #expect(savedKeys["OPENAI_COMPATIBLE_API_KEY"] == "gw-test-key")
        #expect(state.keyAccountsForBrain.contains("OPENAI_COMPATIBLE_API_KEY"))
        #expect(state.keyAccountsForBrain.contains("DASHSCOPE_API_KEY"))
        #expect(!state.needsSimpleSetup)
    }

    @MainActor
    @Test("Unexpected Qwen disconnect automatically attempts one silent reconnect before surfacing error")
    func qwenDisconnectAutoReconnectsOnceThenStops() throws {
        let suite = "ai.freefall.tests.qwen.reconnect.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(store: defaults)
        state.keyIsSaved = { $0 == "DASHSCOPE_API_KEY" }
        state.live = true
        state.cloudListenActive = true

        let drop = try JSONDecoder().decode(
            LiveState.self,
            from: Data(#"{"on":false,"provider":"qwen:qwen3.8-omni-flash-realtime","error":"千问实时连接已断开，请点麦克风重连"}"#.utf8)
        )
        var restartedWith: [String] = []
        state.handleLiveState(drop, startLive: { restartedWith.append($0) })

        // First drop triggers automatic reconnect to Qwen realtime
        #expect(restartedWith == [LiveProviders.qwenRealtime])
        #expect(state.live == true)
        #expect(state.cloudListenActive == true)
        #expect(state.liveDetail == "千问实时连接波动，正在自动重连…")

        // Even if the reconnect briefly sends l.on=true and immediately drops (< 30s),
        // it must NOT enter an infinite reconnect loop.
        let briefOn = try JSONDecoder().decode(
            LiveState.self,
            from: Data(#"{"on":true,"provider":"qwen:qwen3.8-omni-flash-realtime"}"#.utf8)
        )
        state.handleLiveState(briefOn, startLive: { restartedWith.append($0) })
        state.handleLiveState(drop, startLive: { restartedWith.append($0) })
        #expect(restartedWith.count == 1)
        #expect(state.live == false)
        #expect(state.cloudListenActive == false)
        #expect(state.liveDetail == "千问实时连接已断开，请点麦克风重连")
    }

    @MainActor
    @Test("brainArguments overrides legacy whisper-local config so Qwen realtime is never blocked")
    func brainArgumentsOverridesLegacyWhisperLocal() {
        let suite = "ai.freefall.tests.qwen.stt.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(store: defaults)
        #expect(state.brainArguments.contains("--stt"))
        #expect(!state.brainArguments.contains("whisper-local"))
    }
}
