import FreefallClient
import FreefallCore
import SwiftUI

/// Skydive-style single-page connection settings:
/// Just Vision (URL + Model + API Key), Voice (URL + API Key), and quiet permission status.
struct SettingsView: View {
    @ObservedObject var state: AppState
    var onDone: () -> Void = {}

    @StateObject private var perms = PermissionsModel()
    @StateObject private var mic = MicrophonePermission()

    @ViewState private var visionURL = ""
    @ViewState private var visionModel = ""
    @ViewState private var visionKey = ""
    @ViewState private var replacingVisionKey = false

    @ViewState private var voiceURL = ""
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

    private var hasVisionKey: Bool { KeychainStore.has(account: "OPENAI_COMPATIBLE_API_KEY") }
    private var hasVoiceKey: Bool { KeychainStore.has(account: "VIVIC_VOICE_KEY") }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    visionCard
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
            visionURL = state.openaiCompatibleBaseURL
            visionModel = state.model.isEmpty ? "qwen4-max" : state.model
            voiceURL = state.vivicVoiceURL.isEmpty ? "wss://edsionc.top/duplex/v1/realtime" : state.vivicVoiceURL
            showOptionalVoice = hasVoiceKey || state.live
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
                Text("只需填 1 组视觉模型接口与密钥即可开用；默认使用本机开源持续监听，状态由顶部云朵呈现。")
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

            fieldRow(label: "接口地址") {
                TextField("例如 https://dashscope.aliyuncs.com/compatible-mode/v1", text: $visionURL)
                    .font(T.mono)
                    .textFieldStyle(.roundedBorder)
            }

            fieldRow(label: "模型名称") {
                TextField("qwen4-max", text: $visionModel)
                    .font(T.mono)
                    .textFieldStyle(.roundedBorder)
            }

            fieldRow(label: "API Key") {
                if hasVisionKey && !replacingVisionKey {
                    HStack {
                        Label("已保存在系统钥匙串", systemImage: "checkmark.circle.fill")
                            .font(T.callout)
                            .foregroundStyle(P.landed)
                        Spacer()
                        Button("更换") { replacingVisionKey = true }
                            .buttonStyle(LinkButton())
                    }
                } else {
                    SecureField("粘贴视觉模型 API Key", text: $visionKey)
                        .font(T.mono)
                        .textFieldStyle(.roundedBorder)
                }
            }

            Text("兼容任意 OpenAI 格式视觉网关（自建网关实测首推 qwen4-max，默认自动关思考链；百炼 qwen3-vl-plus 关思考后密集点击易偏位，不推荐主力）。")
                .font(T.caption)
                .foregroundStyle(P.ink3)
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
                fieldRow(label: "语音地址") {
                    TextField("wss://edsionc.top/duplex/v1/realtime", text: $voiceURL)
                        .font(T.mono)
                        .textFieldStyle(.roundedBorder)
                }

                fieldRow(label: "API Key") {
                    if hasVoiceKey && !replacingVoiceKey {
                        HStack {
                            Label("已保存在系统钥匙串", systemImage: "checkmark.circle.fill")
                                .font(T.callout)
                                .foregroundStyle(P.landed)
                            Spacer()
                            Button("更换") { replacingVoiceKey = true }
                                .buttonStyle(LinkButton())
                        }
                    } else {
                        SecureField("粘贴 Vivic Live 语音密钥（不填也能用本机离线语音）", text: $voiceKey)
                            .font(T.mono)
                            .textFieldStyle(.roundedBorder)
                    }
                }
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
                Text("本机语音识别模型")
                    .font(T.body)
                    .foregroundStyle(P.ink)
                Spacer()
                Picker("", selection: $state.localASRModel) {
                    Text("自动").tag("auto")
                    Text("轻快").tag("sensevoice")
                    Text("高精度").tag("qwen3-asr")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 210)
            }
            Text("开启持续监听时麦克风保持常开（系统橙色指示灯亮起），音频仅在本机识别；首次使用自动从国内镜像下载并校验 SHA-256。≥14 GB 内存默认高精度（约 940 MB，运行约占 2.2 GB 内存）；8 GB 内存默认轻快（约 240 MB，运行约占 0.9 GB 内存），建议保持「自动」或「轻快」。")
                .font(T.caption)
                .foregroundStyle(P.ink3)
                .fixedSize(horizontal: false, vertical: true)
            if state.localASRModel == "qwen3-asr" && ProcessInfo.processInfo.physicalMemory < 14 * 1024 * 1024 * 1024 {
                Text("当前 Mac 内存低于 14 GB，高精度模式约占 2.2 GB 内存，可能引起卡顿，建议改回「自动」或「轻快」。")
                    .font(T.caption)
                    .foregroundStyle(P.holdDeep)
                    .fixedSize(horizontal: false, vertical: true)
            }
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
        guard hasVisionKey || !visionKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorNote = "请先填写视觉模型 API Key"
            return
        }
        let ok = state.saveSimpleConnection(
            visionURL: cleanURL,
            visionModel: visionModel,
            visionKey: visionKey.isEmpty ? nil : visionKey,
            voiceURL: cleanVoice,
            voiceKey: voiceKey.isEmpty ? nil : voiceKey
        )
        if ok {
            visionKey = ""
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
