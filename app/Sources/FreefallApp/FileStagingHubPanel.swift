import AppKit
import Combine
import FreefallClient
import FreefallCore
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Lightweight ImageIO thumbnail cache (max 240px) so fanned bare photos look crisp
/// without decoding multi-megapixel camera files inside SwiftUI redraws.
final class HubThumbnailCache {
    static let shared = HubThumbnailCache()
    private let cache = NSCache<NSString, NSImage>()
    private init() { cache.countLimit = 64 }

    func thumbnail(for path: String) -> NSImage? {
        let key = path as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let url = URL(fileURLWithPath: path)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 240,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: 148, height: 104))
        cache.setObject(img, forKey: key)
        return img
    }
}

/// UI model for one staged entry inside Vivic Dive's frameless drop-shelf.
struct StagedHubItem: Identifiable, Equatable {
    let id: String
    var kind: String  // file | image | text | url
    var title: String
    var group: String
    var path: String?
    var textPreview: String?
    var sizeBytes: Int
    var width: Int?
    var height: Int?
    var exists: Bool

    init?(json: [String: JSONValue]) {
        guard let id = json["id"]?.string else { return nil }
        self.id = id
        self.kind = json["kind"]?.string ?? "file"
        self.title = json["title"]?.string ?? "未命名"
        self.group = json["group"]?.string ?? "默认"
        self.path = json["path"]?.string
        self.textPreview = json["text_preview"]?.string
        self.sizeBytes = json["size_bytes"]?.int ?? 0
        self.width = json["width"]?.int
        self.height = json["height"]?.int
        self.exists = json["exists"]?.bool ?? true
    }

    init(id: String, kind: String, title: String, group: String = "默认",
         path: String? = nil, textPreview: String? = nil, sizeBytes: Int = 0,
         width: Int? = nil, height: Int? = nil, exists: Bool = true) {
        self.id = id
        self.kind = kind
        self.title = title
        self.group = group
        self.path = path
        self.textPreview = textPreview
        self.sizeBytes = sizeBytes
        self.width = width
        self.height = height
        self.exists = exists
    }
}

/// Invisible until needed: completely hidden when empty, softly catches dragged files
/// along the right edge, and floats bare fanned photos with a tiny handwritten caption —
/// zero container boxes, zero header bars, zero buttons. Just drop and speak.
final class FileStagingHubController {
    private var panel: NSPanel?
    private let state: AppState
    private var dragMonitor: Any?
    private var itemsObserver: AnyCancellable?
    private var dragHintActive = false
    private var lastDragChangeCount: Int = -1
    private var dragHideWork: DispatchWorkItem?
    private let shelfSize = NSSize(width: 240, height: 224)

    init(state: AppState) {
        self.state = state
    }

    func start() {
        ensurePanel()
        installDragMonitor()
        itemsObserver = state.$hubItems
            .combineLatest(state.$label)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in self?.refreshVisibility() }
        refreshVisibility()
    }

    func stop() {
        if let m = dragMonitor {
            NSEvent.removeMonitor(m)
            dragMonitor = nil
        }
        itemsObserver?.cancel()
        itemsObserver = nil
        if let p = panel {
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: true)
            p.orderOut(nil)
        }
    }

    func setExpanded(_ open: Bool) {
        dragHintActive = open
        refreshVisibility()
    }

    func toggle() {
        setExpanded(!dragHintActive)
    }

    private func installDragMonitor() {
        guard dragMonitor == nil else { return }
        lastDragChangeCount = NSPasteboard(name: .drag).changeCount
        dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] _ in
            guard let self else { return }
            let dragPB = NSPasteboard(name: .drag)
            // Only treat as a real file drag when NSPasteboard.drag actually updated (avoids false pops on text selection)
            guard dragPB.changeCount != self.lastDragChangeCount else { return }
            let hasFiles = dragPB.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            let hasImage = dragPB.types?.contains(.tiff) == true || dragPB.types?.contains(.png) == true
            guard hasFiles || hasImage else { return }
            let mouse = NSEvent.mouseLocation
            let activeScreen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
            if let screen = activeScreen, mouse.x > screen.frame.maxX - 300 {
                DispatchQueue.main.async {
                    if !self.dragHintActive {
                        self.dragHintActive = true
                        self.refreshVisibility(on: screen)
                    }
                    self.dragHideWork?.cancel()
                    let hide = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.lastDragChangeCount = NSPasteboard(name: .drag).changeCount
                        self.dragHintActive = false
                        self.refreshVisibility()
                    }
                    self.dragHideWork = hide
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: hide)
                }
            }
        }
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let host = NSHostingController(rootView: FileStagingHubView(state: state))
        let p = NSPanel(contentViewController: host)
        p.styleMask = [.borderless, .nonactivatingPanel]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.sharingType = .none
        panel = p
    }

    private func refreshVisibility(on targetScreen: NSScreen? = nil) {
        ensurePanel()
        guard let p = panel, let screen = targetScreen ?? NSScreen.main else { return }
        let shouldShow = !state.hubItems.isEmpty || dragHintActive
        if !shouldShow {
            p.ignoresMouseEvents = true
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: true)
            p.orderOut(nil)
            return
        }
        let vf = screen.visibleFrame
        let x = vf.maxX - shelfSize.width - 28
        let y = vf.minY + 130
        let frame = NSRect(x: x, y: y, width: shelfSize.width, height: shelfSize.height)
        p.setFrame(frame, display: true)
        // Only accept mouse drops when user isn't mid-autonomous execution; truthfully report click-through state to Executor!
        let actingNow = state.label == .working && !dragHintActive
        p.ignoresMouseEvents = actingNow
        OwnWindows.set(p.windowNumber, ignoresMouseEvents: p.ignoresMouseEvents)
        p.orderFrontRegardless()
    }
}

/// Pure frameless floating photo/file stack — zero window box, zero header, zero buttons.
/// Drag files onto the edge to stage; speak to Vivic Live to send or clear.
struct FileStagingHubView: View {
    @ObservedObject var state: AppState
    var onCollapse: () -> Void = {}

    @Environment(\.colorScheme) private var scheme
    @ViewState private var dropTargeted = false

    private var captionInk: Color {
        scheme == .dark ? Color.white.opacity(0.66) : Color(red: 0.14, green: 0.16, blue: 0.21, opacity: 0.62)
    }

    private var captionHalo: Color {
        scheme == .dark ? Color.black.opacity(0.75) : Color.white.opacity(0.92)
    }

    private var summaryCaption: String {
        let images = state.hubItems.filter { $0.kind == "image" }.count
        let total = state.hubItems.count
        if total == 0 { return "" }
        if images == total { return "\(images) 张" }
        return "\(total) 项"
    }

    var body: some View {
        VStack(alignment: .center, spacing: 10) {
            if state.hubItems.isEmpty {
                // Only shown while physically dragging files near the right screen edge:
                // a whisper-thin edge strip flush on the border — zero floating boxes or dashed ovals.
                HStack {
                    Spacer()
                    Capsule()
                        .fill(dropTargeted ? Color(red: 0.88, green: 0.31, blue: 0.18).opacity(0.75) : captionInk.opacity(0.28))
                        .frame(width: dropTargeted ? 4.5 : 3, height: dropTargeted ? 104 : 76)
                        .padding(.trailing, 4)
                        .animation(.easeOut(duration: 0.16), value: dropTargeted)
                }
                .frame(height: 146)
            } else {
                // Bare physical fanned thumbnails floating directly over the desktop
                ZStack {
                    let previewItems = Array(state.hubItems.prefix(3).reversed())
                    ForEach(Array(previewItems.enumerated()), id: \.element.id) { idx, item in
                        bareFloatingCard(item, index: idx, total: previewItems.count)
                    }
                }
                .frame(width: 210, height: 150)
                .scaleEffect(dropTargeted ? 1.04 : 1.0)
                .animation(.easeOut(duration: 0.18), value: dropTargeted)

                Text(summaryCaption)
                    .font(SketchFont.hand(size: 16.5))
                    .foregroundStyle(captionInk)
                    .shadow(color: captionHalo, radius: 7, y: 1)
            }
        }
        .frame(width: 240, height: 224)
        .background(Color.clear)
        .contentShape(Rectangle())
        .onDrop(of: [.fileURL, .image, .utf8PlainText, .url], isTargeted: $dropTargeted) { providers in
            state.importDroppedProviders(providers, group: nil)
            return true
        }
    }

    @ViewBuilder
    private func bareFloatingCard(_ item: StagedHubItem, index: Int, total: Int) -> some View {
        let angles: [Double] = total == 1 ? [-1.5] : (total == 2 ? [-6.5, 3.5] : [-7.5, 5.5, -1.5])
        let offsets: [CGSize] = total == 1
            ? [.zero]
            : (total == 2 ? [CGSize(width: -12, height: 4), CGSize(width: 10, height: -4)]
                          : [CGSize(width: -16, height: 6), CGSize(width: 18, height: -4), CGSize(width: 0, height: 10)])
        let angle = angles[min(index, angles.count - 1)]
        let off = offsets[min(index, offsets.count - 1)]

        cardVisual(item)
            .frame(width: 148, height: 104)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.white.opacity(scheme == .dark ? 0.85 : 0.96), lineWidth: 2.8)
            )
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.42 : 0.18), radius: 14, y: 8)
            .rotationEffect(.degrees(angle))
            .offset(off)
            .onDrag {
                if let path = item.path {
                    return NSItemProvider(object: NSURL(fileURLWithPath: path))
                }
                return NSItemProvider(object: (item.textPreview ?? item.title) as NSString)
            }
    }

    @ViewBuilder
    private func cardVisual(_ item: StagedHubItem) -> some View {
        if item.kind == "image", let path = item.path, let nsImg = HubThumbnailCache.shared.thumbnail(for: path) {
            Image(nsImage: nsImg)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else if item.kind == "image" {
            // Crisp editorial placeholder when sample image file isn't on disk (e.g. --shot preview)
            ZStack {
                LinearGradient(
                    colors: item.id == "h1"
                        ? [Color(red: 0.12, green: 0.23, blue: 0.37), Color(red: 0.23, green: 0.51, blue: 0.96), Color(red: 0.96, green: 0.62, blue: 0.04)]
                        : (item.id == "h2"
                            ? [Color(red: 0.88, green: 0.91, blue: 0.95), Color(red: 0.78, green: 0.83, blue: 0.90)]
                            : [Color(red: 0.09, green: 0.13, blue: 0.20), Color(red: 0.20, green: 0.26, blue: 0.34)]),
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                VStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.white.opacity(0.88))
                        .frame(width: 66, height: 36)
                    Text(item.title)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                }
            }
        } else {
            ZStack(alignment: .bottomLeading) {
                Color(nsColor: scheme == .dark ? NSColor(hex: 0x252932) : NSColor(hex: 0xFAFBFD))
                VStack(alignment: .leading, spacing: 6) {
                    Image(systemName: item.kind == "text" ? "doc.plaintext" : "doc.fill")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(Theme.Palette.ink2)
                    Text(item.title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.Palette.ink)
                        .lineLimit(2)
                }
                .padding(12)
            }
        }
    }
}
