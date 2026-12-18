import FreefallClient
import FreefallCore
import SwiftUI

/// Skydive-style minimalist menu-bar popover: pure Chinese, zero mode clutter, ready to act.
struct PopoverView: View {
    @ObservedObject var state: AppState
    var openSettings: () -> Void = {}
    var openHistory: () -> Void = {}
    @FocusState var askFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 12)

            if state.needsSimpleSetup {
                setupCard
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            } else if let note = state.brainNote, state.status != .connected {
                problemBanner(note)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            }

            askField
                .padding(.horizontal, 16)

            liveRow
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 14)

            if let a = state.answer {
                Divider().overlay(P.hairline)
                answerCard(a)
                    .padding(16)
            }

            if let t = state.current {
                Divider().overlay(P.hairline)
                nowCard(t)
                    .padding(16)
            }

            if !state.recent.isEmpty {
                Divider().overlay(P.hairline)
                recentList
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }

            Divider().overlay(P.hairline)
            footer
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .frame(width: 336)
        .background(P.surface.opacity(Theme.Accessibility.reduceTransparency ? 1 : 0))
    }

    // MARK: - Header

    private var statusBadge: (String, Color) {
        if state.needsSimpleSetup { return ("待配置", P.hold) }
        switch state.status {
        case .off: return ("未连接", P.ink3)
        case .connecting: return ("连接中", P.hold)
        case .unreachable: return ("连接失败", P.cutaway)
        case .connected:
            switch state.menuBarActivity.displayLabel {
            case .idle: return (state.live ? "聆听中" : "已就绪", P.landed)
            case .listening: return ("聆听中", P.canopy)
            case .thinking: return ("思考中", P.sky)
            case .working: return ("操作中", P.canopy)
            case .waiting: return ("待确认", P.hold)
            case .paused: return ("已暂停", P.ink3)
            case .done: return ("已完成", P.landed)
            case .error: return ("异常", P.cutaway)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            ZStack {
                VivicCloudShape()
                    .fill(VivicBrandStyle.primaryGradient)
                    .frame(width: 22, height: 15)
                VivicCloudShape()
                    .fill(VivicBrandStyle.innerBloom)
                    .frame(width: 22, height: 15)
            }
            Text("Vivic Dive")
                .font(T.headline)
                .foregroundStyle(P.ink)
            Spacer()
            HStack(spacing: 5) {
                Circle().fill(statusBadge.1).frame(width: 6, height: 6)
                Text(statusBadge.0)
                    .font(T.caption)
                    .foregroundStyle(P.ink2)
            }
            .accessibilityElement(children: .combine)
            Button(action: openSettings) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13))
                    .foregroundStyle(P.ink2)
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .help("连接设置")
            .accessibilityLabel("连接设置")
        }
    }

    // MARK: - Setup & Diagnostics

    private var setupCard: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("填一把 DeepSeek 或阿里云百炼密钥即可开始")
                    .font(T.label)
                    .foregroundStyle(P.ink)
                Text("也可一把百炼密钥全包，或自定义视觉网关")
                    .font(T.caption)
                    .foregroundStyle(P.ink2)
            }
            Spacer(minLength: 4)
            Button("去设置", action: openSettings)
                .buttonStyle(PrimaryButton())
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(P.hairlineStrong, lineWidth: 0.5))
    }

    private func problemBanner(_ note: String) -> some View {
        let failed: Bool = { if case .unreachable = state.status { return true }; return false }()
        return HStack(alignment: .top, spacing: 8) {
            if failed {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(P.cutaway)
            } else {
                ProgressView().controlSize(.mini)
            }
            Text(note)
                .font(T.callout)
                .foregroundStyle(P.ink2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            if failed {
                Button("重试") { state.connect() }.buttonStyle(LinkButton())
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
        .accessibilityElement(children: .combine)
    }

    // MARK: - Input & Live Voice

    private var askField: some View {
        let micOn = state.cloudListenActive
        return HStack(spacing: 8) {
            Button { micOn ? state.stopListening() : state.startListening() } label: {
                ZStack {
                    Circle().fill(micOn ? P.canopy : Color.clear)
                    Circle().stroke(micOn ? Color.clear : P.canopy, lineWidth: 1.2)
                    Image(systemName: micOn ? "waveform" : "mic.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(micOn ? .white : P.canopy)
                }
                .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(micOn ? "关闭持续监听" : (state.qwenRealtimeEnabled ? "开启千问极速实时监听" : "开启 DeepSeek 持续监听"))
            .help(state.qwenRealtimeEnabled ? "阿里云千问实时音视频流，开口即动作。再点一次关闭。" : "DeepSeek 云端识别语音，静音不上传。再点一次关闭。")

            TextField(micOn ? (state.liveDetail ?? "正在持续聆听… 随时说话或喊停") : (state.qwenRealtimeEnabled ? "点左侧麦克风开启千问极速实时，或输入任务…" : "点左侧麦克风持续聆听，或直接输入任务…"), text: $state.draft)
                .textFieldStyle(.plain)
                .font(T.body)
                .foregroundStyle(P.ink)
                .focused($askFocused)
                .onSubmit {
                    if state.needsSimpleSetup {
                        openSettings()
                    } else {
                        state.ask(state.draft)
                    }
                }
        }
        .padding(.leading, 6)
        .padding(.trailing, 10)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.field).fill(P.surfaceSunken))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.field)
                .stroke(askFocused ? P.canopy.opacity(0.6) : P.hairline, lineWidth: askFocused ? 1.5 : 0.5)
        )
    }

    private var liveRow: some View {
        let hasLiveErr = !state.live && (state.liveDetail?.isEmpty == false)
        return HStack(spacing: 10) {
            Circle()
                .fill(state.cloudLiveActive ? P.landed : (hasLiveErr ? P.cutaway : P.ink3.opacity(0.6)))
                .frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text("云端语音通话（可选 · Vivic Live）")
                    .font(T.label)
                    .foregroundStyle(P.ink)
                Text(state.liveDetail ?? (state.qwenRealtimeEnabled ? "麦克风使用千问极速实时档，可另开语音通话" : "麦克风使用 DeepSeek 持续监听，可另开语音通话"))
                    .font(T.caption)
                    .foregroundStyle(hasLiveErr ? P.cutaway : P.ink2)
                    .lineLimit(2)
            }
            Spacer()
            Toggle("", isOn: Binding(get: { state.cloudLiveActive }, set: { state.setLive($0) }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .accessibilityLabel("全双工语音")
        }
    }

    // MARK: - Answer, Now & Recent

    private func answerCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("回复").font(T.caption).foregroundStyle(P.ink2)
                Spacer()
                Button("关闭") { state.answer = nil }.buttonStyle(LinkButton())
            }
            Text(text)
                .font(T.body)
                .foregroundStyle(P.ink)
                .lineLimit(6)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                Button("复制") { state.copyAnswer() }.buttonStyle(SecondaryButton())
                Spacer()
                if let note = state.answerNote { Text(note).font(T.caption).foregroundStyle(P.ink2) }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
    }

    private func nowCard(_ t: TaskRecord) -> some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { ctx in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(t.title).font(T.headline).foregroundStyle(P.ink).lineLimit(1)
                    Spacer()
                    Text(elapsed(t.duration)).font(T.mono.monospacedDigit()).foregroundStyle(P.ink2)
                    Button { state.stop() } label: {
                        HStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 1.5).fill(P.cutaway).frame(width: 7, height: 7)
                            Text("停止").font(T.label).foregroundStyle(P.ink)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(Capsule().fill(P.surface))
                        .overlay(Capsule().stroke(P.hairlineStrong, lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("停止任务")
                }
                if !t.steps.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(t.steps.suffix(4)) { s in
                            HStack(spacing: 8) {
                                StepGlyph(status: s.status, time: ctx.date.timeIntervalSinceReferenceDate)
                                Text(s.text)
                                    .font(s.status == .active ? T.label : T.caption)
                                    .foregroundStyle(s.status == .todo ? P.ink3 : P.ink)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .frame(height: 20)
                        }
                    }
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
        }
    }

    private var recentList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("最近").font(T.caption).foregroundStyle(P.ink2)
                Spacer()
                Button("全部", action: openHistory).buttonStyle(LinkButton())
            }
            ForEach(state.recent) { t in
                HStack(spacing: 8) {
                    StepGlyph(status: t.landed ? .done : .failed)
                    Text(t.title)
                        .font(T.body)
                        .foregroundStyle(P.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text(formatDuration(t.duration))
                        .font(T.mono.monospacedDigit())
                        .foregroundStyle(P.ink3)
                }
                .frame(height: 24)
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 14) {
            Button("连接设置", action: openSettings).buttonStyle(LinkButton())
            Button("历史记录", action: openHistory).buttonStyle(LinkButton())
            Spacer()
            Text("连按两下 Esc 急停").font(T.caption).foregroundStyle(P.ink2)
            Button("退出") { NSApp.terminate(nil) }.buttonStyle(LinkButton())
        }
    }

    private func elapsed(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
}
