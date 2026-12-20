import AppKit
import FreefallClient
import FreefallCore
import SwiftUI

/// UI model for one entry in Vivic Dive's real-time controllable task queue.
struct LiveQueueItem: Identifiable, Equatable {
    let id: Int
    var title: String
    var status: String  // queued | active | waiting | done | cancelled | failed
    var priority: String  // normal | urgent
    var origin: String
    var epoch: Int
    var hubItemIDs: [String]
    var notes: [String]
    var error: String?

    init?(json: [String: JSONValue]) {
        guard let id = json["id"]?.int else { return nil }
        self.id = id
        self.title = json["title"]?.string ?? ""
        self.status = json["status"]?.string ?? "queued"
        self.priority = json["priority"]?.string ?? "normal"
        self.origin = json["origin"]?.string ?? "user"
        self.epoch = json["epoch"]?.int ?? 1
        self.hubItemIDs = (json["hub_item_ids"]?.array ?? []).compactMap(\.string)
        self.notes = (json["notes"]?.array ?? []).compactMap(\.string)
        self.error = json["error"]?.string
    }

    init(id: Int, title: String, status: String, priority: String = "normal",
         origin: String = "user", epoch: Int = 1, hubItemIDs: [String] = [],
         notes: [String] = [], error: String? = nil) {
        self.id = id
        self.title = title
        self.status = status
        self.priority = priority
        self.origin = origin
        self.epoch = epoch
        self.hubItemIDs = hubItemIDs
        self.notes = notes
        self.error = error
    }

    func toMarginSketch() -> MarginTaskSketch {
        let kind: MarginTaskSketch.Kind
        switch status {
        case "active", "waiting":
            kind = .active
        case "done":
            kind = .done
        case "cancelled":
            kind = .cancelled
        default:
            kind = priority == "urgent" ? .urgent : .queued
        }
        let sub: String? = {
            if kind == .active { return notes.last }
            if kind == .urgent { return notes.last ?? "刚插进来的" }
            return nil
        }()
        return MarginTaskSketch(id: id, title: title, kind: kind, note: sub)
    }
}

/// Borderless floating panel that still accepts keyboard input when explicitly focused.
final class KeyableFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Pure frameless click-through handwritten margin controller (backup if toggled from menu).
/// In normal live use, tasks draw straight onto the main screen overlay via `HandDrawnMarginTasksView`.
final class TaskQueuePanelController {
    private var panel: NSPanel?
    private let state: AppState
    private(set) var isVisible = false

    init(state: AppState) {
        self.state = state
    }

    func toggle() {
        isVisible ? hide() : show()
    }

    func show() {
        if panel == nil {
            let view = TaskQueuePanelView(state: state)
            let host = NSHostingController(rootView: view)
            let p = NSPanel(contentViewController: host)
            p.styleMask = [.borderless, .nonactivatingPanel]
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.ignoresMouseEvents = true
            p.level = .floating
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            p.sharingType = .none
            p.setContentSize(NSSize(width: 332, height: 320))
            if let screen = NSScreen.main {
                let vf = screen.visibleFrame
                p.setFrameOrigin(NSPoint(x: vf.maxX - 348, y: vf.maxY - 360))
            }
            panel = p
        }
        if let p = panel {
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: true)
            p.orderFrontRegardless()
        }
        isVisible = true
    }

    func hide() {
        if let p = panel {
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: true)
            p.orderOut(nil)
        }
        isVisible = false
    }
}

/// Pure frameless handwritten task sketch — zero cards, zero background boxes, zero buttons.
struct TaskQueuePanelView: View {
    @ObservedObject var state: AppState
    var onClose: () -> Void = {}

    private var sketches: [MarginTaskSketch] {
        var out: [MarginTaskSketch] = []
        if let recentDone = state.liveQueueHistory.first(where: { $0.status == "done" }) {
            out.append(recentDone.toMarginSketch())
        }
        out.append(contentsOf: state.liveQueueItems.map { $0.toMarginSketch() })
        if let recentCancel = state.liveQueueHistory.first(where: { $0.status == "cancelled" }) {
            out.append(recentCancel.toMarginSketch())
        }
        return out
    }

    var body: some View {
        Group {
            if sketches.isEmpty {
                Color.clear.frame(width: 1, height: 1)
            } else {
                HandDrawnMarginTasksView(tasks: sketches)
                    .padding(16)
            }
        }
        .background(Color.clear)
    }
}
