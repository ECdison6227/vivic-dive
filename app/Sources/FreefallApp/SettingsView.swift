import FreefallClient
import FreefallCore
import SwiftUI

/// Minimal two-card setup: Alibaba Cloud Bailian Qwen realtime stream + heavy task brain
/// (reuses Bailian Qwen 4 Max by default, or switches to DeepSeek / custom gateway).
struct SettingsView: View {
    @ObservedObject var state: AppState
    var onDone: () -> Void = {}

    @StateObject private var perms = PermissionsModel()
    @StateObject private var mic = MicrophonePermission()

    @ViewState private var dashScopeKey = ""
    @ViewState private var replacingDashScopeKey = false

    @ViewState private var visionMode = AppState.VisionMode.dashScope
    @ViewState private var deepSeekKey = ""
    @ViewState private var replacingDeepSeekKey = false
    @ViewState private var visionURL = ""
    @ViewState private var visionModel = ""
    @ViewState private var visionKey = ""
    @ViewState private var replacingVisionKey = false

    @ViewState private var savedNote: String?
    @ViewState private var errorNote: String?

    static func appChoices(_ saved: String) -> [String] {
        var apps = AppState.shareableApps()
        if !saved.isEmpty, !apps.contains(saved) { apps.insert(saved, at: 0) }
        return apps
    }

    private var hasDashScopeKey: Bool { state.keyIsSaved("DASHSCOPE_API_KEY") }
    private var hasDeepSeekKey: Bool { state.keyIsSaved("DEEPSEEK_API_KEY") }
    private var hasGatewayKey: Bool { state.keyIsSaved("OPENAI_COMPATIBLE_API_KEY") }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    realtimeCard
                    brainCard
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
        .frame(minHeight: 400, idealHeight: 540, maxHeight: 580)
        .background(P.surface)
        .tint(P.canopy)
        .onAppear {
            visionMode = AppState.VisionMode(rawValue: state.provider) ?? .dashScope
            visionURL = state.openaiCompatibleBaseURL
            visionModel = visionMode == .gateway && !state.model.isEmpty ? state.model : AppState.VisionMode.gateway.provider.defaultModel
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
                Text("千问实时音视频流听看操作，复杂大脑可选千问 4 Max、DeepSeek 或自定义网关。")
                    .font(T.callout)
                    .foregroundStyle(P.ink2)
            }
            Spacer()
        }
    }

    // MARK: - Primary Qwen Realtime Card

    private var realtimeCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("实时音视频流（阿里云百炼 · 千问）")
                .font(T.headline)
                .foregroundStyle(P.ink)

            keyField("阿里云百炼 API Key", saved: hasDashScopeKey, value: $dashScopeKey, replacing: $replacingDashScopeKey)

            Text("开启麦克风后，声音与实时桌面画面直连阿里云千问（无需额外语音识别与合成），默认静音只用屏幕文字和画圈回复。")
                .font(T.caption)
                .foregroundStyle(P.ink3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(P.canopy.opacity(0.4), lineWidth: 1))
    }

    // MARK: - Heavy Brain Card

    private var brainCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("复杂任务大脑（多步重活与打字任务）")
                .font(T.headline)
                .foregroundStyle(P.ink)

            Picker("复杂任务大脑", selection: $visionMode) {
                Text("千问 4 Max（复用百炼）").tag(AppState.VisionMode.dashScope)
                Text("DeepSeek").tag(AppState.VisionMode.deepSeek)
                Text("自定义网关").tag(AppState.VisionMode.gateway)
            }
            .labelsHidden()
            .pickerStyle(.segmented)

            if visionMode == .dashScope {
                Label("已自动复用上方阿里云百炼 Key（一把 Key 全包）", systemImage: "checkmark.circle.fill")
                    .font(T.callout)
                    .foregroundStyle(P.landed)
                Text("前台实时流、快速视觉定位与后台复杂任务全部共用同一把百炼密钥。")
                    .font(T.caption)
                    .foregroundStyle(P.ink3)
            } else if visionMode == .deepSeek {
                keyField("DeepSeek API Key", saved: hasDeepSeekKey, value: $deepSeekKey, replacing: $replacingDeepSeekKey)
                Text("后台复杂多步任务与打字任务使用 deepseek-flash（已开精准坐标、关思考）。")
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
        guard hasDashScopeKey || !dashScopeKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorNote = "请先填写阿里云百炼 API Key"
            return
        }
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
        let brainKey: String?
        switch visionMode {
        case .dashScope:
            brainKey = nil
        case .deepSeek:
            guard hasDeepSeekKey || !deepSeekKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                errorNote = "请先填写 DeepSeek API Key"
                return
            }
            brainKey = deepSeekKey
        case .gateway:
            guard hasGatewayKey || !visionKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                errorNote = "请先填写视觉模型 API Key"
                return
            }
            brainKey = visionKey
        }
        let ok = state.saveSimpleConnection(
            visionURL: cleanURL,
            visionModel: visionModel,
            visionKey: brainKey,
            visionMode: visionMode,
            dashScopeKey: dashScopeKey
        )
        if ok {
            visionKey = ""
            deepSeekKey = ""
            dashScopeKey = ""
            replacingDeepSeekKey = false
            replacingDashScopeKey = false
            replacingVisionKey = false
            savedNote = "已保存，正在连接…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { onDone() }
        } else {
            errorNote = "写入钥匙串失败，请重试"
        }
    }
}
