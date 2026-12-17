import FreefallClient
import FreefallCore
import SwiftUI

/// Vision and continuous listening share one DeepSeek account. Vivic Live is optional.
struct SettingsView: View {
    @ObservedObject var state: AppState
    var onDone: () -> Void = {}

    @StateObject private var perms = PermissionsModel()
    @StateObject private var mic = MicrophonePermission()

    @ViewState private var visionMode = AppState.VisionMode.deepSeek
    @ViewState private var deepSeekKey = ""
    @ViewState private var replacingDeepSeekKey = false
    @ViewState private var visionURL = ""
    @ViewState private var visionModel = ""
    @ViewState private var visionKey = ""
    @ViewState private var replacingVisionKey = false

    @ViewState private var voiceURL = ""
    @ViewState private var voiceProvider = LiveProviders.vivicDefault
    @ViewState private var voiceKey = ""
    @ViewState private var replacingVoiceKey = false
    @ViewState private var showOptionalVoice = false

    @ViewState private var savedNote: String?
    @ViewState private var errorNote: String?

    static func appChoices(_ saved: String) -> [String] {
        var apps = AppState.shareableApps()
        if !saved.isEmpty, !apps.contains(saved) { apps.insert(saved, at: 0) }
        return apps
    }

    private var hasDeepSeekKey: Bool { state.keyIsSaved("DEEPSEEK_API_KEY") }
    private var hasGatewayKey: Bool { state.keyIsSaved("OPENAI_COMPATIBLE_API_KEY") }
    private var hasVoiceKey: Bool { state.keyIsSaved("VIVIC_VOICE_KEY") }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    visionCard
                    recognitionCard
                    voiceCard
                    preferencesCard
                    permissionsRow
                }
                .padding(.horizontal, 22)
                .padding(.top, 26)
                .padding(.bottom, 16)
            }

            Divider().overlay(P.hairline)

            actionBar
                .padding(.horizontal, 22)
                .padding(.vertical, 12)
        }
        .frame(width: 480)
        .frame(minHeight: 420, idealHeight: 640, maxHeight: 640)
        .background(P.surface)
        .tint(P.canopy)
        .onAppear {
            visionMode = AppState.VisionMode(rawValue: state.provider) ?? .deepSeek
            visionURL = state.openaiCompatibleBaseURL
            visionModel = visionMode == .gateway && !state.model.isEmpty ? state.model : AppState.VisionMode.gateway.provider.defaultModel
            voiceURL = state.vivicVoiceURL.isEmpty ? "wss://edsionc.top/duplex/v1/realtime" : state.vivicVoiceURL
            voiceProvider = state.liveProvider
            showOptionalVoice = state.cloudLiveActive
            perms.poll()
            mic.refresh()
        }
        .onDisappear {
            perms.stopPolling()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                VivicCloudShape()
                    .fill(VivicBrandStyle.primaryGradient)
                    .frame(width: 26, height: 18)
                VivicCloudShape()
                    .fill(VivicBrandStyle.innerBloom)
                    .frame(width: 26, height: 18)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Vivic Dive 连接设置")
                    .font(T.title)
                    .foregroundStyle(P.ink)
                Text("用一把 DeepSeek 密钥看屏和听写，也可单独选择视觉网关。")
                    .font(T.callout)
                    .foregroundStyle(P.ink2)
            }
            Spacer()
        }
    }

    // MARK: - Vision Model Card

    private var visionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("视觉模型（看屏与操作）")
                .font(T.headline)
                .foregroundStyle(P.ink)

            Picker("视觉模型", selection: $visionMode) {
                Text("DeepSeek（单 Key 全包）").tag(AppState.VisionMode.deepSeek)
                Text("自定义网关（如千问）").tag(AppState.VisionMode.gateway)
            }
            .labelsHidden()
            .pickerStyle(.segmented)

            if visionMode == .deepSeek {
                deepSeekField
                Text("使用 deepseek-flash，已开启精准坐标并关闭思考。")
                    .font(T.caption)
                    .foregroundStyle(P.ink3)
            } else {
                fieldRow(label: "接口地址") {
                    TextField("https://dashscope.aliyuncs.com/compatible-mode/v1", text: $visionURL)
                        .font(T.mono)
                        .textFieldStyle(.roundedBorder)
                }
                fieldRow(label: "模型名称") {
                    TextField("qwen4-max", text: $visionModel)
                        .font(T.mono)
                        .textFieldStyle(.roundedBorder)
                }
                keyField("视觉模型 API Key", saved: hasGatewayKey, value: $visionKey, replacing: $replacingVisionKey)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(P.hairline, lineWidth: 0.5))
    }

    private var deepSeekField: some View {
        keyField("DeepSeek API Key", saved: hasDeepSeekKey, value: $deepSeekKey, replacing: $replacingDeepSeekKey)
    }

    private func keyField(_ title: String, saved: Bool, value: Binding<String>, replacing: Binding<Bool>) -> some View {
        fieldRow(label: "API Key") {
            if saved && !replacing.wrappedValue {
                HStack {
                    Label("已保存在系统钥匙串", systemImage: "checkmark.circle.fill")
                        .font(T.callout)
                        .foregroundStyle(P.landed)
                    Spacer()
                    Button("更换") { replacing.wrappedValue = true }
                        .buttonStyle(LinkButton())
                }
            } else {
                SecureField(title, text: value)
                    .font(T.mono)
                    .textFieldStyle(.roundedBorder)
            }
        }
    }

    private var recognitionCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("语音识别（DeepSeek ASR · 纯云端无本地模型）")
                .font(T.headline)
                .foregroundStyle(P.ink)
            if visionMode == .deepSeek {
                Label("已自动复用上方 DeepSeek Key（无需重复填写）", systemImage: "checkmark.circle.fill")
                    .font(T.callout)
                    .foregroundStyle(P.landed)
            } else {
                deepSeekField
            }
            Text(visionMode == .gateway
                 ? "持续监听只将检测到的语音片段发给 DeepSeek。静音不传不花钱，不填也可打字使用。"
                 : "持续监听只将检测到的语音片段发给 DeepSeek。静音不传不花钱。")
                .font(T.caption)
                .foregroundStyle(P.ink3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(P.hairline, lineWidth: 0.5))
    }

    // MARK: - Voice Engine Card

    private var voiceCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(Theme.Motion.snappy) { showOptionalVoice.toggle() }
            } label: {
                HStack {
                    Text("可选：全双工语音通话（Vivic Live）")
                        .font(T.headline)
                        .foregroundStyle(P.ink)
                    Spacer()
                    Text(hasVoiceKey ? "已配置" : (showOptionalVoice ? "收起" : "展开"))
                        .font(T.caption)
                        .foregroundStyle(hasVoiceKey ? P.landed : P.ink3)
                    Image(systemName: showOptionalVoice ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(P.ink3)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showOptionalVoice {
                fieldRow(label: "回复方式") {
                    Picker("回复方式", selection: $voiceProvider) {
                        Text("语音回复").tag(LiveProviders.vivicDefault)
                        Text("仅文字（省钱）").tag(LiveProviders.vivicDive)
                        if ![LiveProviders.vivicDefault, LiveProviders.vivicDive].contains(state.liveProvider) {
                            Text(state.liveProvider).tag(state.liveProvider)
                        }
                    }
                    .labelsHidden()
                }

                fieldRow(label: "语音地址") {
                    TextField("wss://edsionc.top/duplex/v1/realtime", text: $voiceURL)
                        .font(T.mono)
                        .textFieldStyle(.roundedBorder)
                }

                keyField("Vivic Live API Key", saved: hasVoiceKey, value: $voiceKey, replacing: $replacingVoiceKey)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(P.hairline, lineWidth: 0.5))
    }

    // MARK: - Quiet Preferences

    private var preferencesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("敏感操作前弹窗确认（发消息、删除、支付）", isOn: $state.confirmRisky)
                .font(T.body)
            Toggle("教学/后台模式显示彩色 AI 指针（前台操控使用真鼠标配彩色拖尾）", isOn: $state.showBuddy)
                .font(T.body)
            HStack {
                Text("屏幕边缘流光（后台/教学）")
                    .font(T.body)
                    .foregroundStyle(P.ink)
                Spacer()
                Picker("", selection: $state.auraIntensity) {
                    ForEach(AuraIntensity.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 210)
            }
        }
        .toggleStyle(CanopySwitch())
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(P.hairline, lineWidth: 0.5))
    }

    // MARK: - System Permissions

    private var permissionsRow: some View {
        HStack(spacing: 12) {
            permChip("屏幕录制", ok: perms.screen) { PermissionsModel.open("Privacy_ScreenCapture") }
            permChip("辅助功能", ok: perms.accessibility) { PermissionsModel.open("Privacy_Accessibility") }
            permChip("麦克风", ok: mic.status == .authorized) {
                Task { await mic.resolve { PermissionsModel.open("Privacy_Microphone") } }
            }
            Spacer()
        }
    }

    private func permChip(_ title: String, ok: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(ok ? P.landed : P.hold)
                    .frame(width: 6, height: 6)
                Text(ok ? title : "开启\(title)")
                    .font(T.caption)
                    .foregroundStyle(ok ? P.ink2 : P.ink)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(P.surfaceSunken))
            .overlay(Capsule().stroke(ok ? P.hairline : P.hold.opacity(0.6), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Save Action

    private var actionBar: some View {
        HStack(spacing: 12) {
            if let err = errorNote {
                Text(err).font(T.callout).foregroundStyle(P.cutaway)
            } else if let ok = savedNote {
                Text(ok).font(T.callout).foregroundStyle(P.landed)
            } else {
                Text("密钥仅存本机钥匙串，连按两下 Esc 随时急停。")
                    .font(T.caption)
                    .foregroundStyle(P.ink3)
            }
            Spacer()
            Button("保存并连接") { save() }
                .buttonStyle(PrimaryButton())
        }
    }

    private func fieldRow<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(label)
                .font(T.label)
                .foregroundStyle(P.ink2)
                .frame(width: 64, alignment: .leading)
            content()
        }
    }

    private func save() {
        errorNote = nil
        savedNote = nil
        let cleanURL = visionURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if visionMode == .gateway {
            guard !cleanURL.isEmpty else {
                errorNote = "请先填写视觉模型接口地址"
                return
            }
            guard let parsedVision = URL(string: cleanURL),
                  let vScheme = parsedVision.scheme?.lowercased(),
                  let vHost = parsedVision.host, !vHost.isEmpty,
                  vScheme == "https" || (vScheme == "http" && Disclosure.isLoopback(host: vHost)) else {
                errorNote = "远端视觉地址请使用 https://（仅本机允许 http://）"
                return
            }
        }
        let cleanVoice = voiceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanVoice.isEmpty {
            guard let parsedVoice = URL(string: cleanVoice),
                  let aScheme = parsedVoice.scheme?.lowercased(),
                  let aHost = parsedVoice.host, !aHost.isEmpty,
                  aScheme == "wss" || aScheme == "https" || ((aScheme == "ws" || aScheme == "http") && Disclosure.isLoopback(host: aHost)) else {
                errorNote = "远端语音地址请使用 wss://（仅本机允许 ws://）"
                return
            }
        }
        let selectedKey = visionMode == .deepSeek ? deepSeekKey : visionKey
        let hasSavedKey = visionMode == .deepSeek ? hasDeepSeekKey : hasGatewayKey
        guard hasSavedKey || !selectedKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorNote = visionMode == .deepSeek ? "请先填写 DeepSeek API Key" : "请先填写视觉模型 API Key"
            return
        }
        let ok = state.saveSimpleConnection(
            visionURL: cleanURL,
            visionModel: visionModel,
            visionKey: selectedKey,
            voiceURL: cleanVoice,
            voiceKey: voiceKey.isEmpty ? nil : voiceKey,
            voiceProvider: voiceProvider,
            visionMode: visionMode,
            deepSeekKey: deepSeekKey
        )
        if ok {
            visionKey = ""
            deepSeekKey = ""
            replacingDeepSeekKey = false
            voiceKey = ""
            replacingVisionKey = false
            replacingVoiceKey = false
            savedNote = "已保存，正在连接…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { onDone() }
        } else {
            errorNote = "写入钥匙串失败，请重试"
        }
    }
}
