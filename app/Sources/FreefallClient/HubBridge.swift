import AppKit
import ApplicationServices
import Carbon
import Foundation
import FreefallCore
import ImageIO

/// Native macOS bridge for Vivic Dive's AI-aware File Staging Hub (`hub.action`):
/// - `copy_files`: places staged file URLs onto `NSPasteboard.general` so AI's next
///   Cmd+V pastes multiple photos/files straight into WeChat, Feishu, Mail, or browsers.
///   When `strip_exif` is true, strips GPS/EXIF losslessly via ImageIO (supports JPEG,
///   PNG, WebP, and HEIC) into a private temp copy and fails closed on error.
/// - `copy_text`: writes staged text snippets to `NSPasteboard.general`.
/// - `pick_dialog`: verifies via Accessibility that the frontmost window/sheet is a
///   genuine Open/Save panel before injecting `Cmd+Shift+G` -> paste -> Return -> Return.
/// - `reveal`: highlights staged files in Finder.
public enum HubActionBridge {
    private static let dialogQueue = DispatchQueue(label: "vivicdive.hub.dialog", qos: .userInteractive)
    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp", "tif", "tiff"]

    @discardableResult
    public static func perform(_ action: HubAction) -> Bool {
        switch action.action {
        case "copy_files":
            let rawPaths = (action.paths ?? []).filter { FileManager.default.fileExists(atPath: $0) }
            guard !rawPaths.isEmpty else { return false }
            let finalPaths: [String]
            if action.strip_exif == true {
                var cleaned: [String] = []
                for path in rawPaths {
                    let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
                    if imageExtensions.contains(ext) {
                        guard let stripped = stripExifLossless(path: path) else {
                            // Fail closed: never copy original GPS-tagged image when strip_exif was requested.
                            return false
                        }
                        cleaned.append(stripped)
                    } else {
                        cleaned.append(path)
                    }
                }
                finalPaths = cleaned
            } else {
                finalPaths = rawPaths
            }
            let urls = finalPaths.map { NSURL(fileURLWithPath: $0) }
            let pb = NSPasteboard.general
            pb.clearContents()
            var writers: [NSPasteboardWriting] = urls
            if urls.count == 1, let path = urls[0].path, let img = NSImage(contentsOfFile: path) {
                writers.append(img)
            }
            return pb.writeObjects(writers)

        case "copy_text":
            guard let text = action.text, !text.isEmpty else { return false }
            let pb = NSPasteboard.general
            pb.clearContents()
            return pb.setString(text, forType: .string)

        case "reveal":
            let urls = (action.paths ?? []).compactMap { path -> URL? in
                guard FileManager.default.fileExists(atPath: path) else { return nil }
                return URL(fileURLWithPath: path)
            }
            guard !urls.isEmpty else { return false }
            NSWorkspace.shared.activateFileViewerSelecting(urls)
            return true

        case "pick_dialog":
            guard let first = action.paths?.first, FileManager.default.fileExists(atPath: first) else { return false }
            guard isFrontmostFileDialog() else { return false }
            return injectIntoOpenDialog(path: first)

        default:
            return false
        }
    }

    /// Strips GPS & EXIF metadata natively via macOS ImageIO (supports JPEG, PNG, HEIC, TIFF)
    /// without mutating the original file. Returns nil on any failure (fail-closed).
    public static func stripExifLossless(path: String) -> String? {
        let srcURL = URL(fileURLWithPath: path)
        guard let src = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
              let uti = CGImageSourceGetType(src)
        else { return nil }

        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".vivicdive/hub/clean", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            return nil
        }

        let dstURL = dir.appendingPathComponent("clean_\(UUID().uuidString.prefix(8))_\(srcURL.lastPathComponent)")
        guard let dst = CGImageDestinationCreateWithURL(dstURL as CFURL, uti, 1, nil) else { return nil }

        let options: [CFString: Any] = [
            kCGImageMetadataShouldExcludeGPS: true,
            kCGImagePropertyGPSDictionary: kCFNull as Any,
            kCGImagePropertyExifDictionary: kCFNull as Any,
            kCGImagePropertyExifAuxDictionary: kCFNull as Any,
            kCGImagePropertyIPTCDictionary: kCFNull as Any,
            kCGImagePropertyTIFFDictionary: kCFNull as Any,
        ]
        CGImageDestinationAddImageFromSource(dst, src, 0, options as CFDictionary)
        guard CGImageDestinationFinalize(dst),
              FileManager.default.fileExists(atPath: dstURL.path)
        else {
            try? FileManager.default.removeItem(at: dstURL)
            return nil
        }
        return dstURL.path
    }

    /// Verifies via Accessibility that the active frontmost window or sheet is an
    /// actual macOS Open/Save file panel before sending `Cmd+Shift+G` + paste + Return.
    public static func isFrontmostFileDialog() -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        let axApp = AXNode(AXUIElementCreateApplication(app.processIdentifier))
        guard let winRef = axApp.attr(kAXFocusedWindowAttribute),
              CFGetTypeID(winRef) == AXUIElementGetTypeID()
        else { return false }
        let win = AXNode(winRef as! AXUIElement)
        let role = win.role
        let subrole = win.subrole
        let identifier = win.identifier.lowercased()
        let title = win.title.lowercased()

        // macOS NSOpenPanel / NSSavePanel exposes role AXSheet or AXDialog / subrole AXDialog
        let isSheetOrDialog = (role == "AXSheet" || role == "AXDialog" || subrole == "AXDialog" || subrole == "AXSystemDialog")
        if identifier.contains("open-panel") || identifier.contains("save-panel") || identifier.contains("nsopenpanel") {
            return true
        }
        if isSheetOrDialog {
            let cues = ["open", "save", "choose", "select", "upload", "attach", "export",
                        "打开", "保存", "选择", "上传", "选取", "附加", "导出"]
            if cues.contains(where: { title.contains($0) }) { return true }
            // Check if the dialog has a child sheet/browser typical of NSOpenPanel
            if let children = win.attr(kAXChildrenAttribute) as? [AXUIElement] {
                for child in children.prefix(24) {
                    let c = AXNode(child)
                    if c.role == "AXSheet" || c.role == "AXBrowser" || c.identifier.lowercased().contains("open-panel") {
                        return true
                    }
                }
            }
        }
        // Also check attached sheet on the main window
        if let sheets = win.attr(kAXChildrenAttribute) as? [AXUIElement] {
            for child in sheets.prefix(12) {
                let c = AXNode(child)
                if c.role == "AXSheet" {
                    return true
                }
            }
        }
        return false
    }

    /// Opens macOS Go-to-Folder sheet (`Cmd+Shift+G`), pastes `path`, confirms twice,
    /// and restores the previous plain-text clipboard only if unchanged.
    private static func injectIntoOpenDialog(path: String) -> Bool {
        guard !IsSecureEventInputEnabled() else { return false }
        let pb = NSPasteboard.general
        let savedText = pb.string(forType: .string)
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(path, forType: .string)
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        pb.writeObjects([item])
        let writtenChangeCount = pb.changeCount

        let prevSource = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
        let asciiSource = TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue()
        var switchedIME = false
        if let prevSource, let asciiSource, !CFEqual(prevSource, asciiSource) {
            TISSelectInputSource(asciiSource)
            switchedIME = true
        }

        let poster = CGEventPoster()
        let cmdShift = CGEventFlags.maskCommand.rawValue | CGEventFlags.maskShift.rawValue
        let cmdOnly = CGEventFlags.maskCommand.rawValue
        let steps: [OSEvent] = [
            OSEvent(.keyDown, key: "g", flags: cmdShift),
            OSEvent(.keyUp, key: "g", flags: cmdShift),
            OSEvent(.sleep, ms: 260),
            OSEvent(.keyDown, key: "v", flags: cmdOnly),
            OSEvent(.keyUp, key: "v", flags: cmdOnly),
            OSEvent(.sleep, ms: 160),
            OSEvent(.keyDown, key: "return"),
            OSEvent(.keyUp, key: "return"),
            OSEvent(.sleep, ms: 260),
            OSEvent(.keyDown, key: "return"),
            OSEvent(.keyUp, key: "return"),
        ]
        dialogQueue.async {
            for step in steps {
                try? poster.post(step, to: .system)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                if switchedIME, let prevSource {
                    TISSelectInputSource(prevSource)
                }
                if pb.changeCount == writtenChangeCount, let savedText {
                    pb.clearContents()
                    pb.setString(savedText, forType: .string)
                }
            }
        }
        return true
    }
}
