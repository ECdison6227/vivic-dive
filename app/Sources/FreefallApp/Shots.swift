import AppKit
import FreefallClient
import FreefallCore
import SwiftUI

/// `FreefallApp --shot NAME`: render one window with sample data so the
/// design can be checked against the mock. No brain, no microphone, no prompts.
enum Shots {
    static var keep: [AnyObject] = []
    static let suite = "ai.freefall.app.shots"

    /// Sample settings go to a throwaway suite. They used to go to the user's
    /// own settings: a shot of the dry-run page left the real install on the
    /// Demo model, which plans and never acts.
    static func isolateSettings(store given: UserDefaults? = nil) {
        guard let store = given ?? UserDefaults(suiteName: suite) else { exit(2) }
        if given == nil { store.removePersistentDomain(forName: suite) }
        AppState.store = store
        HistoryStore.enabled = false
    }

    static func run(name: String, argv: [String]) {
        isolateSettings()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if let i = argv.firstIndex(of: "--theme"), i + 1 < argv.count {
            app.appearance = NSAppearance(named: argv[i + 1] == "dark" ? .darkAqua : .aqua)
        }
        let state = sample()
        let w: NSWindow
        switch name {
        case "popover", "popover-demo":
            if name == "popover-demo" {  // the Demo model with a Codex CLI signed in
                state.provider = "Demo"
                state.model = "demo"
                state.status = .off
                state.tasks = []
                state.chatgptSignIn = .chatgpt
                state.keyIsSaved = { _ in false }
            }
            let host = NSHostingView(rootView: PopoverView(state: state)
                .background(P.surface)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.popover))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.popover).stroke(P.hairline, lineWidth: 0.5)))
            let size = host.fittingSize
            w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.contentView = host
        case "queue":
            let host = NSHostingView(rootView: TaskQueuePanelView(state: state))
            let size = host.fittingSize
            w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.contentView = host
        case "hub":
            let host = NSHostingView(rootView: FileStagingHubView(state: state))
            w = NSWindow(contentRect: NSRect(origin: .zero, size: NSSize(width: 240, height: 224)), styleMask: [.borderless], backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.contentView = host
        case "demo-reel":
            CGWarpMouseCursorPosition(CGPoint(x: 8, y: 8))
            let frameSize = CGSize(width: 1280, height: 800)
            let photosDir: String? = {
                if let i = argv.firstIndex(of: "--photos-dir"), i + 1 < argv.count { return argv[i + 1] }
                return nil
            }()
            let model = LiveDemoReelModel(state: state, photosDir: photosDir)
            let preview = LiveDemoReelView(model: model, state: state, size: frameSize)
            let host = NSHostingView(rootView: preview)
            w = NSWindow(contentRect: NSRect(origin: .zero, size: frameSize), styleMask: [.borderless], backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.contentView = host
            model.start()
        case "desktop", "aura":
            let frameSize = CGSize(width: 1280, height: 800)
            let preview = DesktopSketchPreview(state: state, size: frameSize)
            let host = NSHostingView(rootView: preview)
            w = NSWindow(contentRect: NSRect(origin: .zero, size: frameSize), styleMask: [.borderless], backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.contentView = host
        case _ where name == "onboarding" || name.hasPrefix("onboarding-"):
            // onboarding (agent), onboarding-share, -permissions, -voice, -practice (old names still work)
            let step = OnboardingRender.step(named: String(name.dropFirst("onboarding".count).drop { $0 == "-" }))
            w = AppWindows.make("onboarding", state: state)
            w.contentViewController = NSHostingController(rootView: OnboardingView(state: state, flow: .walked(to: step)))
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
        default:
            w = AppWindows.make(name, state: state)
        }
        w.level = .floating
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.center()
        w.orderFrontRegardless()
        keep.append(w)
        let duration: Double = {
            if let i = argv.firstIndex(of: "--seconds"), i + 1 < argv.count, let v = Double(argv[i + 1]) { return v }
            return name == "demo-reel" ? 16.5 : 4.0
        }()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            let mainH = CGDisplayBounds(CGMainDisplayID()).height
            let f = w.frame
            let s = String(format: "%.0f,%.0f,%.0f,%.0f", f.minX, mainH - f.maxY, f.width, f.height)
            if let i = argv.firstIndex(of: "--frame-file"), i + 1 < argv.count {
                try? String(w.windowNumber).write(toFile: argv[i + 1], atomically: true, encoding: .utf8)
            }
            if let i = argv.firstIndex(of: "--rect-file"), i + 1 < argv.count {
                try? s.write(toFile: argv[i + 1], atomically: true, encoding: .utf8)
            }
            print("window \(w.windowNumber) \(s)")
            fflush(stdout)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { exit(0) }
        app.run()
    }

    /// Sample tasks shaped like the design mock. Never saved to disk.
    static func sample() -> AppState {
        let s = AppState.shared
        s.keyIsSaved = { _ in true }  // the sample has a working model: no Keychain read, no offer
        s.chatgptSignIn = .missing  // and the Codex CLI is never run for a shot
        s.status = .connected
        s.label = .waiting
        s.mode = .background
        let now = Date()
        func step(_ id: String, _ line: String, _ text: String, _ st: Step.Status, _ c: [Double], waited: Double? = nil) -> Step {
            var x = Step(id: id, line: line, text: text, status: st)
            if c.count == 6 { (x.see, x.send, x.think, x.act, x.app, x.check) = (c[0], c[1], c[2], c[3], c[4], c[5]) }
            x.waitedMs = waited
            return x
        }
        var current = TaskRecord(id: "9", title: "Search for Jev", state: "active", started: now.addingTimeInterval(-6), mode: "background")
        current.steps = [
            step("c1", "say \"search for Jev\"", "Heard \"search for Jev\"", .done, [120, 60, 520, 40, 80, 80]),
            step("c2", "click 712 116", "Clicked the search field", .done, [90, 40, 610, 60, 210, 130]),
            step("c3", "type \"Jev\"", "Typed \"Jev\"", .done, [80, 40, 430, 90, 120, 80]),
            step("c4", "click 852 116", "Press Search", .waiting, []),
            step("c5", "done \"Check the results\"", "Check the results", .todo, []),
        ]
        var t1 = TaskRecord(id: "8", title: "Search for Jev", state: "done", started: now.addingTimeInterval(-600), ended: now.addingTimeInterval(-591.6), mode: "background",
                            notes: ["Typed Jev in Directory and pressed Search after the 3 s confirm. One result, Jev Lindqvist."])
        t1.steps = [
            step("a1", "click 712 116", "Clicked the search field", .done, [90, 40, 610, 120, 180, 100]),
            step("a2", "type \"Jev\"", "Typed into the field", .done, [80, 40, 430, 90, 120, 80]),
            step("a3", "click 852 116", "Pressed Search", .done, [90, 40, 410, 3260, 120, 100], waited: 3000),
            step("a4", "check \"Results for Jev\"", "Confirmed one result", .done, [60, 30, 300, 0, 0, 70]),
        ]
        let t2 = TaskRecord(id: "7", title: "Rename the Q4 deck in Finder", state: "done", started: now.addingTimeInterval(-7200), ended: now.addingTimeInterval(-7186), mode: "background")
        let t3 = TaskRecord(id: "6", title: "Find the Kitehouse invoice in Mail", state: "done", started: now.addingTimeInterval(-14400), ended: now.addingTimeInterval(-14378), mode: "dry-run")
        let t4 = TaskRecord(id: "5", title: "Book Thursday 3 pm with Sam", state: "stopped", started: now.addingTimeInterval(-90000), ended: now.addingTimeInterval(-89991), mode: "background")
        s.tasks = [current, t1, t2, t3, t4]
        s.live = true
        s.liveDetail = "Vivic Live 全双工 · 待命中"
        s.liveQueueSeq = 7
        s.liveQueueItems = [
            LiveQueueItem(id: 1, title: "把 3 张照片发到设计评审群", status: "active", priority: "urgent",
                          origin: "voice", hubItemIDs: ["h1", "h2", "h3"], notes: ["正要点发送…"]),
            LiveQueueItem(id: 2, title: "先查明早去上海的高铁票", status: "queued", priority: "urgent",
                          origin: "voice", notes: ["刚插进来的"]),
        ]
        s.liveQueueHistory = [
            LiveQueueItem(id: 0, title: "挑出 3 张现场原图", status: "done", origin: "voice"),
            LiveQueueItem(id: 3, title: "整理下载目录里的报销单", status: "cancelled", origin: "voice"),
        ]
        s.hubGroups = ["待发照片"]
        s.hubItems = [
            StagedHubItem(id: "h1", kind: "image", title: "发布会现场_01.jpg", group: "待发照片", sizeBytes: 1_840_000, width: 2560, height: 1440),
            StagedHubItem(id: "h2", kind: "image", title: "产品架构图_高清.png", group: "待发照片", sizeBytes: 960_000, width: 1920, height: 1080),
            StagedHubItem(id: "h3", kind: "image", title: "展台灯光实拍.jpg", group: "待发照片", sizeBytes: 1_420_000, width: 2400, height: 1600),
        ]
        s.syncMarginTasksToOverlay()
        s.latestLiveCard = LiveCardEvent(
            card_id: "c1",
            title: "Vivic Live 实时卡片",
            icon: "sparkles",
            blocks: [["type": .string("text"), "text": .string("已为你暂存 3 份待发照片并加入实时队列，随时说「停」可取消。")]]
        )
        return s
    }
}

struct VisualEffect: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// Real native SwiftUI composition of Vivic Dive's Sky-style voice-first desktop:
/// ONLY one breathing top dot + whisper screen-edge glow + bare handwritten margin tasks
/// + organic hand-drawn target circle + bare fanned photos — zero boxes, zero buttons.
struct DesktopSketchPreview: View {
    @ObservedObject var state: AppState
    let size: CGSize
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let isDark = scheme == .dark
        let bgColors: [Color] = isDark
            ? [Color(red: 0.08, green: 0.09, blue: 0.12), Color(red: 0.11, green: 0.12, blue: 0.16), Color(red: 0.09, green: 0.09, blue: 0.11)]
            : [Color(red: 0.93, green: 0.95, blue: 0.97), Color(red: 0.91, green: 0.93, blue: 0.96), Color(red: 0.94, green: 0.92, blue: 0.90)]
        let winBg = isDark ? Color(red: 0.13, green: 0.14, blue: 0.18) : Color.white
        let sideBg = isDark ? Color(red: 0.11, green: 0.12, blue: 0.15) : Color(red: 0.96, green: 0.97, blue: 0.98)
        let feedBg = isDark ? Color(red: 0.12, green: 0.13, blue: 0.16) : Color(red: 0.98, green: 0.985, blue: 0.992)
        let targetPt = CGPoint(x: 859, y: 702)

        ZStack(alignment: .topLeading) {
            // Calm macOS desktop wallpaper
            LinearGradient(colors: bgColors, startPoint: .topLeading, endPoint: .bottomTrailing)

            // Quiet macOS top menu bar
            HStack {
                HStack(spacing: 14) {
                    Image(systemName: "apple.logo").font(.system(size: 12))
                    Text("微信").font(.system(size: 12, weight: .semibold))
                    Text("文件").font(.system(size: 12)).foregroundStyle(.secondary)
                    Text("编辑").font(.system(size: 12)).foregroundStyle(.secondary)
                    Text("窗口").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer()
                Text("12月16日 周三 14:28").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .frame(height: 26)
            .background((isDark ? Color.black : Color.white).opacity(0.45))

            // Clean native desktop app window being driven by Vivic Dive
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 7) {
                        Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34)).frame(width: 10.5, height: 10.5)
                        Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18)).frame(width: 10.5, height: 10.5)
                        Circle().fill(Color(red: 0.16, green: 0.78, blue: 0.25)).frame(width: 10.5, height: 10.5)
                    }
                    .padding(.top, 14)
                    .padding(.horizontal, 14)

                    RoundedRectangle(cornerRadius: 7)
                        .fill(Theme.Palette.ink.opacity(0.06))
                        .frame(height: 26)
                        .overlay(Text("搜索").font(.system(size: 11.5)).foregroundStyle(Theme.Palette.ink3).padding(.leading, 10), alignment: .leading)
                        .padding(.horizontal, 12)

                    VStack(spacing: 4) {
                        chatSideRow("设", "设计评审群 (12)", "林岚：现场图拍好了直接发群里", active: true)
                        chatSideRow("产", "产品发布同步", "Q4 路演终稿已同步", active: false)
                        chatSideRow("文", "文件传输助手", "[图片] 架构草图_v3.png", active: false)
                    }
                    .padding(.horizontal, 8)
                    Spacer()
                }
                .frame(width: 220)
                .background(sideBg)

                Divider().overlay(Theme.Palette.hairline)

                VStack(spacing: 0) {
                    HStack {
                        Text("设计评审群").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Theme.Palette.ink)
                        Text("12 人").font(.system(size: 11.5)).foregroundStyle(Theme.Palette.ink3)
                        Spacer()
                    }
                    .padding(.horizontal, 18)
                    .frame(height: 46)
                    .background(winBg)

                    Divider().overlay(Theme.Palette.hairline)

                    VStack(alignment: .leading, spacing: 16) {
                        HStack(alignment: .top, spacing: 10) {
                            RoundedRectangle(cornerRadius: 7).fill(Color.gray.opacity(0.45)).frame(width: 28, height: 28)
                                .overlay(Text("林").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.white))
                            VStack(alignment: .leading, spacing: 4) {
                                Text("林岚 · 14:25").font(.system(size: 10.5)).foregroundStyle(Theme.Palette.ink3)
                                Text("下午三点评审会前，把外景挑好的三张原图发群里，我们一起核对下光线和构图。")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(Theme.Palette.ink)
                                    .padding(.horizontal, 12).padding(.vertical, 9)
                                    .background(RoundedRectangle(cornerRadius: 11).fill(winBg))
                                    .overlay(RoundedRectangle(cornerRadius: 11).stroke(Theme.Palette.hairline, lineWidth: 0.6))
                            }
                            Spacer(minLength: 80)
                        }
                        HStack(alignment: .top, spacing: 10) {
                            Spacer(minLength: 100)
                            VStack(alignment: .trailing, spacing: 4) {
                                Text("我 · 14:27").font(.system(size: 10.5)).foregroundStyle(Theme.Palette.ink3)
                                Text("好，已经丢在桌面边上了，马上发过去。")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(Theme.Palette.ink)
                                    .padding(.horizontal, 12).padding(.vertical, 9)
                                    .background(RoundedRectangle(cornerRadius: 11).fill(Theme.Palette.sky.opacity(isDark ? 0.22 : 0.16)))
                            }
                            RoundedRectangle(cornerRadius: 7).fill(Theme.Palette.ink).frame(width: 28, height: 28)
                                .overlay(Text("程").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(winBg))
                        }
                        Spacer()
                    }
                    .padding(20)
                    .background(feedBg)

                    Divider().overlay(Theme.Palette.hairline)

                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            ForEach(["h1", "h2", "h3"], id: \.self) { id in
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(LinearGradient(
                                        colors: id == "h1" ? [.blue, .orange] : (id == "h2" ? [.gray.opacity(0.3), .blue.opacity(0.25)] : [.black.opacity(0.8), .orange.opacity(0.7)]),
                                        startPoint: .topLeading, endPoint: .bottomTrailing
                                    ))
                                    .frame(width: 60, height: 44)
                                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.Palette.hairline, lineWidth: 0.6))
                            }
                        }
                        Text("现场拍的三张原图发好了，大家看下。").font(.system(size: 12.5)).foregroundStyle(Theme.Palette.ink)
                        HStack {
                            Text("按 Enter 发送").font(.system(size: 11)).foregroundStyle(Theme.Palette.ink3)
                            Spacer()
                            Text("发送")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(isDark ? Color.black : Color.white)
                                .padding(.horizontal, 18).padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 7).fill(isDark ? Color.white.opacity(0.92) : Color(red: 0.11, green: 0.13, blue: 0.18)))
                        }
                    }
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    .frame(height: 148)
                    .background(winBg)
                }
            }
            .frame(width: 840, height: 648)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(Theme.Palette.hairline, lineWidth: 0.8))
            .shadow(color: Color.black.opacity(isDark ? 0.45 : 0.12), radius: 34, y: 14)
            .offset(x: 68, y: 84)

            // Whisper screen-edge ambient glow
            ScreenEdgeAuraView(
                phase: .acting,
                intensity: 0.82,
                setting: .standard,
                micLevel: 0.35,
                speakerLevel: 0.2,
                focusPoint: targetPt,
                screenSize: size
            )
            .frame(width: size.width, height: size.height)

            // THE ONLY TOP ELEMENT: single tiny breathing dot — nothing else!
            PresenceDotView(phase: .acting, micLevel: 0.4, speakerLevel: 0.2, time: 1.2, active: true)
                .position(x: size.width / 2, y: 46)

            // Pure handwritten margin task notes directly on right desktop margin (ZERO boxes/buttons)
            HandDrawnMarginTasksView(tasks: state.overlay.model.marginTasks)
                .offset(x: 944, y: 112)

            // Pure frameless floating fanned photos on lower-right margin (ZERO boxes/buttons)
            FileStagingHubView(state: state)
                .offset(x: 960, y: 472)

            // Organic hand-drawn pen oval + arrow + handwritten note right over "发送"
            HandDrawnTargetSketchView(center: targetPt, note: "点这里发出去", screenSize: size)
        }
        .frame(width: size.width, height: size.height)
    }

    private func chatSideRow(_ badge: String, _ title: String, _ sub: String, active: Bool) -> some View {
        HStack(spacing: 9) {
            RoundedRectangle(cornerRadius: 7)
                .fill(active ? Color(red: 0.23, green: 0.36, blue: 0.54) : Color.gray.opacity(0.42))
                .frame(width: 30, height: 30)
                .overlay(Text(badge).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.white))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.Palette.ink).lineLimit(1)
                Text(sub).font(.system(size: 10.5)).foregroundStyle(Theme.Palette.ink2).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(active ? Theme.Palette.ink.opacity(0.07) : Color.clear))
    }
}


/// Drives a live 60fps real-time demonstration of Vivic Dive's native SwiftUI + Core Animation components:
/// single breathing top dot, whisper edge glow, frameless photo staging, live handwritten margin tasks
/// (active underline, real-time urgent insertion, animated hand-drawn cancellation strikethrough),
/// character-by-character typing, organic hand-drawn target circle & click send.
final class LiveDemoReelModel: ObservableObject {
    @Published var elapsed: Double = 0
    @Published var phase: AuraPhase = .listening
    @Published var auraIntensity: Double = 0.52
    @Published var micLevel: Double = 0.15
    @Published var speakerLevel: Double = 0.0
    @Published var showShelfDropHint = false
    @Published var shelfVisible = false
    @Published var photosInComposer = false
    @Published var typedText = ""
    @Published var targetProgress: CGFloat = 0
    @Published var clickRipple: Double? = nil
    @Published var sentPhotos = false
    @Published var tasks: [MarginTaskSketch] = []
    @Published var underlineProgress: CGFloat = 0
    @Published var strikeProgress: CGFloat = 0

    private let state: AppState
    let photoPaths: [String]
    private let fullMessage = "外景挑好的三张原图发好了，大家看下光线和构图。"
    private var timer: Timer?
    private var startTime: Double = 0
    private var lastStage: Int = -1

    init(state: AppState, photosDir: String? = nil) {
        self.state = state
        if let dir = photosDir {
            let candidates = ["photo1.jpg", "photo2.jpg", "photo3.jpg"].map { (dir as NSString).appendingPathComponent($0) }
            self.photoPaths = candidates.filter { FileManager.default.fileExists(atPath: $0) }
        } else {
            self.photoPaths = []
        }
        state.hubItems = []
    }

    func start() {
        startTime = CACurrentMediaTime()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    private func setTasksIfStage(_ stage: Int, _ next: [MarginTaskSketch]) {
        guard lastStage != stage else { return }
        lastStage = stage
        tasks = next
    }

    private func tick() {
        let raw = CACurrentMediaTime() - startTime
        elapsed = raw
        // Hold calm pure-desktop opening for 0.9s so screencapture catches beat 0 cleanly
        let t = max(0, raw - 0.9)

        // Organic breathing audio levels
        let wave = 0.5 + 0.5 * sin(raw * 5.0) * cos(raw * 2.2)

        // 16s crisp choreography:
        // 0.0 - 1.6s: Pure clean desktop — ONLY the single top listening dot + whisper sky edge glow
        // 1.6 - 3.0s: Right-edge hand-drawn dashed catch oval ("松手放这里") appears softly
        // 3.0 - 5.0s: 3 real bare fanned photos land on right margin + handwritten task list + red wavy underline
        // 5.0 - 7.4s: Acting mode (coral dot + warm edge glow), photos drop into composer, message types live
        // 7.4 - 10.0s: Hand-drawn vermilion oval + curved arrow + "点这里发出去" circles "发送", clicks at 9.3s -> sent!
        // 10.0 - 13.0s: Urgent task inserts ("↑ 先查明早去上海的高铁票") + at 11.4s squiggly pen strikethrough cancels old task
        // 13.0 - 16.0s: Transitions smoothly to executing inserted rail task (thinking indigo -> speaking jade green)

        if t < 1.6 {
            phase = .listening
            auraIntensity = 0.40 + 0.14 * min(1, t / 1.0)
            micLevel = 0.28 + 0.32 * wave
            speakerLevel = 0
            showShelfDropHint = false
            shelfVisible = false
            setTasksIfStage(0, [])
        } else if t < 3.0 {
            phase = .listening
            auraIntensity = 0.56
            micLevel = 0.35 + 0.3 * wave
            showShelfDropHint = true
            shelfVisible = true
            if !state.hubItems.isEmpty { state.hubItems = [] }
            setTasksIfStage(1, [])
        } else if t < 5.0 {
            phase = .thinking
            auraIntensity = 0.68
            micLevel = 0.08
            showShelfDropHint = false
            shelfVisible = true
            if state.hubItems.isEmpty {
                state.hubItems = [
                    StagedHubItem(id: "h1", kind: "image", title: "外景取景_海岸线.jpg", group: "待发照片", path: photoPaths.count > 0 ? photoPaths[0] : nil),
                    StagedHubItem(id: "h2", kind: "image", title: "公路光影_原图.jpg", group: "待发照片", path: photoPaths.count > 1 ? photoPaths[1] : nil),
                    StagedHubItem(id: "h3", kind: "image", title: "海岛暮色_实拍.jpg", group: "待发照片", path: photoPaths.count > 2 ? photoPaths[2] : nil),
                ]
            }
            setTasksIfStage(2, [
                MarginTaskSketch(id: 0, title: "挑出 3 张外景原图", kind: .done),
                MarginTaskSketch(id: 1, title: "把 3 张照片发到设计评审群", kind: .active, note: "准备贴入原图…"),
                MarginTaskSketch(id: 3, title: "整理下载目录里的报销单", kind: .queued),
            ])
            underlineProgress = CGFloat(min(1.0, max(0.0, (t - 3.2) / 0.85)))
        } else if t < 7.4 {
            phase = .acting
            auraIntensity = 0.86
            micLevel = 0
            shelfVisible = true
            photosInComposer = true
            let frac = min(1.0, max(0.0, (t - 5.25) / 1.85))
            let chars = Int(round(Double(fullMessage.count) * frac))
            typedText = String(fullMessage.prefix(chars))
            underlineProgress = 1.0
            setTasksIfStage(3, [
                MarginTaskSketch(id: 0, title: "挑出 3 张外景原图", kind: .done),
                MarginTaskSketch(id: 1, title: "把 3 张照片发到设计评审群", kind: .active, note: "正在输入说明文字…"),
                MarginTaskSketch(id: 3, title: "整理下载目录里的报销单", kind: .queued),
            ])
        } else if t < 10.0 {
            phase = .acting
            auraIntensity = 0.92
            shelfVisible = true
            typedText = t >= 9.35 ? "" : fullMessage
            photosInComposer = t < 9.35
            targetProgress = CGFloat(min(1.0, max(0.0, (t - 7.45) / 0.90)))
            setTasksIfStage(4, [
                MarginTaskSketch(id: 0, title: "挑出 3 张外景原图", kind: .done),
                MarginTaskSketch(id: 1, title: "把 3 张照片发到设计评审群", kind: .active, note: "正要点发送…"),
                MarginTaskSketch(id: 3, title: "整理下载目录里的报销单", kind: .queued),
            ])
            if t >= 9.35 {
                if clickRipple == nil { clickRipple = raw }
                sentPhotos = true
            }
        } else if t < 13.0 {
            let isStrikePhase = t >= 11.4
            phase = isStrikePhase ? .interrupted : .listening
            auraIntensity = isStrikePhase ? 0.78 : 0.62
            micLevel = isStrikePhase ? 0.12 : (0.45 + 0.35 * wave)
            targetProgress = 0
            clickRipple = nil
            shelfVisible = false
            if !state.hubItems.isEmpty { state.hubItems = [] }
            if !isStrikePhase {
                strikeProgress = 0
                setTasksIfStage(5, [
                    MarginTaskSketch(id: 0, title: "挑出 3 张外景原图", kind: .done),
                    MarginTaskSketch(id: 1, title: "把 3 张照片发到设计评审群", kind: .done),
                    MarginTaskSketch(id: 2, title: "先查明早去上海的高铁票", kind: .urgent, note: "刚插进来的"),
                    MarginTaskSketch(id: 3, title: "整理下载目录里的报销单", kind: .queued),
                ])
            } else {
                strikeProgress = CGFloat(min(1.0, max(0.0, (t - 11.45) / 0.70)))
                setTasksIfStage(6, [
                    MarginTaskSketch(id: 0, title: "挑出 3 张外景原图", kind: .done),
                    MarginTaskSketch(id: 1, title: "把 3 张照片发到设计评审群", kind: .done),
                    MarginTaskSketch(id: 2, title: "先查明早去上海的高铁票", kind: .urgent, note: "刚插进来的"),
                    MarginTaskSketch(id: 3, title: "整理下载目录里的报销单", kind: .cancelled),
                ])
            }
        } else {
            let speaking = t >= 14.3
            phase = speaking ? .speaking : .thinking
            auraIntensity = speaking ? 0.66 : 0.72
            micLevel = 0
            speakerLevel = speaking ? (0.35 + 0.45 * wave) : 0
            underlineProgress = CGFloat(min(1.0, max(0.0, (t - 13.1) / 0.65)))
            strikeProgress = 1.0
            setTasksIfStage(speaking ? 8 : 7, [
                MarginTaskSketch(id: 1, title: "把 3 张照片发到设计评审群", kind: .done),
                MarginTaskSketch(id: 2, title: "先查明早去上海的高铁票", kind: .active, note: speaking ? "明天 08:00 虹桥二等座有余票" : "正在查明早余票…"),
                MarginTaskSketch(id: 3, title: "整理下载目录里的报销单", kind: .cancelled),
            ])
        }
    }
}

struct LiveDemoReelView: View {
    @ObservedObject var model: LiveDemoReelModel
    @ObservedObject var state: AppState
    let size: CGSize
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let isDark = scheme == .dark
        let bgColors: [Color] = isDark
            ? [Color(red: 0.08, green: 0.09, blue: 0.12), Color(red: 0.11, green: 0.12, blue: 0.16), Color(red: 0.09, green: 0.09, blue: 0.11)]
            : [Color(red: 0.93, green: 0.95, blue: 0.97), Color(red: 0.91, green: 0.93, blue: 0.96), Color(red: 0.94, green: 0.92, blue: 0.90)]
        let winBg = isDark ? Color(red: 0.13, green: 0.14, blue: 0.18) : Color.white
        let sideBg = isDark ? Color(red: 0.11, green: 0.12, blue: 0.15) : Color(red: 0.96, green: 0.97, blue: 0.98)
        let feedBg = isDark ? Color(red: 0.12, green: 0.13, blue: 0.16) : Color(red: 0.98, green: 0.985, blue: 0.992)
        let targetPt = CGPoint(x: 859, y: 702)

        ZStack(alignment: .topLeading) {
            LinearGradient(colors: bgColors, startPoint: .topLeading, endPoint: .bottomTrailing)

            // Quiet macOS menu bar
            HStack {
                HStack(spacing: 14) {
                    Image(systemName: "apple.logo").font(.system(size: 12))
                    Text("微信").font(.system(size: 12, weight: .semibold))
                    Text("文件").font(.system(size: 12)).foregroundStyle(.secondary)
                    Text("编辑").font(.system(size: 12)).foregroundStyle(.secondary)
                    Text("窗口").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer()
                Text("12月16日 周三 14:28").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .frame(height: 26)
            .background((isDark ? Color.black : Color.white).opacity(0.45))

            // Clean macOS chat window driven live by Vivic Dive
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 7) {
                        Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34)).frame(width: 10.5, height: 10.5)
                        Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18)).frame(width: 10.5, height: 10.5)
                        Circle().fill(Color(red: 0.16, green: 0.78, blue: 0.25)).frame(width: 10.5, height: 10.5)
                    }
                    .padding(.top, 14)
                    .padding(.horizontal, 14)

                    RoundedRectangle(cornerRadius: 7)
                        .fill(Theme.Palette.ink.opacity(0.06))
                        .frame(height: 26)
                        .overlay(Text("搜索").font(.system(size: 11.5)).foregroundStyle(Theme.Palette.ink3).padding(.leading, 10), alignment: .leading)
                        .padding(.horizontal, 12)

                    VStack(spacing: 4) {
                        sideRow("设", "设计评审群 (12)", model.sentPhotos ? "我：[图片] ×3 外景挑好的三张…" : "林岚：外景图挑好了直接发群里", active: true)
                        sideRow("产", "产品发布同步", "Q4 路演终稿已同步", active: false)
                        sideRow("文", "文件传输助手", "[图片] 架构草图_v3.png", active: false)
                    }
                    .padding(.horizontal, 8)
                    Spacer()
                }
                .frame(width: 220)
                .background(sideBg)

                Divider().overlay(Theme.Palette.hairline)

                VStack(spacing: 0) {
                    HStack {
                        Text("设计评审群").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Theme.Palette.ink)
                        Text("12 人").font(.system(size: 11.5)).foregroundStyle(Theme.Palette.ink3)
                        Spacer()
                    }
                    .padding(.horizontal, 18)
                    .frame(height: 46)
                    .background(winBg)

                    Divider().overlay(Theme.Palette.hairline)

                    VStack(alignment: .leading, spacing: 14) {
                        HStack(alignment: .top, spacing: 10) {
                            RoundedRectangle(cornerRadius: 7).fill(Color.gray.opacity(0.45)).frame(width: 28, height: 28)
                                .overlay(Text("林").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.white))
                            VStack(alignment: .leading, spacing: 4) {
                                Text("林岚 · 14:25").font(.system(size: 10.5)).foregroundStyle(Theme.Palette.ink3)
                                Text("下午三点评审会前，把外景挑好的三张原图发群里，我们一起核对下光线和构图。")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(Theme.Palette.ink)
                                    .padding(.horizontal, 12).padding(.vertical, 9)
                                    .background(RoundedRectangle(cornerRadius: 11).fill(winBg))
                                    .overlay(RoundedRectangle(cornerRadius: 11).stroke(Theme.Palette.hairline, lineWidth: 0.6))
                            }
                            Spacer(minLength: 70)
                        }

                        HStack(alignment: .top, spacing: 10) {
                            Spacer(minLength: 100)
                            VStack(alignment: .trailing, spacing: 4) {
                                Text("我 · 14:27").font(.system(size: 10.5)).foregroundStyle(Theme.Palette.ink3)
                                Text("好，已经丢在桌面边上了，马上发过去。")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(Theme.Palette.ink)
                                    .padding(.horizontal, 12).padding(.vertical, 9)
                                    .background(RoundedRectangle(cornerRadius: 11).fill(Theme.Palette.sky.opacity(isDark ? 0.22 : 0.16)))
                            }
                            RoundedRectangle(cornerRadius: 7).fill(Theme.Palette.ink).frame(width: 28, height: 28)
                                .overlay(Text("程").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(winBg))
                        }

                        if model.sentPhotos {
                            HStack(alignment: .top, spacing: 10) {
                                Spacer(minLength: 80)
                                VStack(alignment: .trailing, spacing: 6) {
                                    Text("我 · 刚刚").font(.system(size: 10.5)).foregroundStyle(Theme.Palette.ink3)
                                    HStack(spacing: 6) {
                                        miniThumb(0)
                                        miniThumb(1)
                                        miniThumb(2)
                                    }
                                    Text("外景挑好的三张原图发好了，大家看下光线和构图。")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(Theme.Palette.ink)
                                        .padding(.horizontal, 12).padding(.vertical, 8)
                                        .background(RoundedRectangle(cornerRadius: 11).fill(Theme.Palette.sky.opacity(isDark ? 0.22 : 0.16)))
                                }
                                RoundedRectangle(cornerRadius: 7).fill(Theme.Palette.ink).frame(width: 28, height: 28)
                                    .overlay(Text("程").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(winBg))
                            }
                            .transition(.opacity.combined(with: .offset(y: 10)))
                        }
                        Spacer()
                    }
                    .padding(20)
                    .background(feedBg)
                    .animation(.easeOut(duration: 0.28), value: model.sentPhotos)

                    Divider().overlay(Theme.Palette.hairline)

                    VStack(alignment: .leading, spacing: 10) {
                        if model.photosInComposer {
                            HStack(spacing: 8) {
                                miniThumb(0)
                                miniThumb(1)
                                miniThumb(2)
                            }
                            .transition(.opacity.combined(with: .scale(scale: 0.94)))
                        } else {
                            Color.clear.frame(height: 44)
                        }
                        Text(model.typedText.isEmpty ? " " : model.typedText)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Theme.Palette.ink)
                        HStack {
                            Text("按 Enter 发送").font(.system(size: 11)).foregroundStyle(Theme.Palette.ink3)
                            Spacer()
                            Text("发送")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(isDark ? Color.black : Color.white)
                                .padding(.horizontal, 18).padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 7).fill(isDark ? Color.white.opacity(0.92) : Color(red: 0.11, green: 0.13, blue: 0.18)))
                                .scaleEffect(model.clickRipple != nil ? 0.94 : 1.0)
                        }
                    }
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    .frame(height: 148)
                    .background(winBg)
                    .animation(.easeOut(duration: 0.22), value: model.photosInComposer)
                }
            }
            .frame(width: 840, height: 648)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(Theme.Palette.hairline, lineWidth: 0.8))
            .shadow(color: Color.black.opacity(isDark ? 0.45 : 0.12), radius: 34, y: 14)
            .offset(x: 68, y: 84)

            // 1. Whisper screen-edge ambient glow
            ScreenEdgeAuraView(
                phase: model.phase,
                intensity: model.auraIntensity,
                setting: .standard,
                micLevel: model.micLevel,
                speakerLevel: model.speakerLevel,
                focusPoint: model.phase == .acting ? targetPt : nil,
                screenSize: size
            )
            .frame(width: size.width, height: size.height)

            // 2. THE ONLY TOP ELEMENT: single tiny breathing dot
            PresenceDotView(
                phase: model.phase,
                micLevel: model.micLevel,
                speakerLevel: model.speakerLevel,
                time: model.elapsed,
                active: true
            )
            .position(x: size.width / 2, y: 46)

            // 3. Bare handwritten margin task notes (zero boxes, zero buttons)
            if !model.tasks.isEmpty {
                HandDrawnMarginTasksView(
                    tasks: model.tasks,
                    strikeProgress: model.strikeProgress,
                    underlineProgress: model.underlineProgress
                )
                .offset(x: 944, y: 112)
                .transition(.opacity)
            }

            // 4. Bare frameless floating photo drop-shelf (hidden when empty unless dragging)
            if model.shelfVisible {
                FileStagingHubView(state: state)
                    .offset(x: 960, y: 472)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    .animation(.easeOut(duration: 0.26), value: model.shelfVisible)
            }

            // 5. Organic hand-drawn pen oval + curved arrow + click ripple on "发送"
            if model.targetProgress > 0.01 {
                HandDrawnTargetSketchView(
                    center: targetPt,
                    note: "点这里发出去",
                    screenSize: size,
                    drawProgress: model.targetProgress
                )
            }
            if let rStart = model.clickRipple {
                let k = min(1.0, max(0.0, (model.elapsed - rStart) / 0.45))
                Circle()
                    .stroke(Color(red: 0.88, green: 0.31, blue: 0.18), lineWidth: 2.2)
                    .frame(width: 28, height: 28)
                    .scaleEffect(0.5 + 1.5 * k)
                    .opacity(max(0, 0.85 * (1 - k)))
                    .position(targetPt)
            }
        }
        .frame(width: size.width, height: size.height)
    }

    @ViewBuilder
    private func miniThumb(_ idx: Int) -> some View {
        if idx < model.photoPaths.count, let nsImg = HubThumbnailCache.shared.thumbnail(for: model.photoPaths[idx]) {
            Image(nsImage: nsImg)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 64, height: 46)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Theme.Palette.hairline, lineWidth: 0.6))
        } else {
            RoundedRectangle(cornerRadius: 6)
                .fill(LinearGradient(
                    colors: idx == 0 ? [.blue, .orange] : (idx == 1 ? [.gray.opacity(0.35), .blue.opacity(0.28)] : [.black.opacity(0.82), .orange.opacity(0.75)]),
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ))
                .frame(width: 64, height: 46)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.Palette.hairline, lineWidth: 0.6))
        }
    }

    private func sideRow(_ badge: String, _ title: String, _ sub: String, active: Bool) -> some View {
        HStack(spacing: 9) {
            RoundedRectangle(cornerRadius: 7)
                .fill(active ? Color(red: 0.23, green: 0.36, blue: 0.54) : Color.gray.opacity(0.42))
                .frame(width: 30, height: 30)
                .overlay(Text(badge).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.white))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.Palette.ink).lineLimit(1)
                Text(sub).font(.system(size: 10.5)).foregroundStyle(Theme.Palette.ink2).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(active ? Theme.Palette.ink.opacity(0.07) : Color.clear))
    }
}
