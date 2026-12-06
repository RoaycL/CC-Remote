import Cocoa
import AVFoundation
import FlutterMacOS
import desktop_multi_window
// import bitsdojo_window_macos

import desktop_drop
import device_info_plus
import flutter_custom_cursor
import package_info_plus
import path_provider_foundation
import screen_retriever
import sqflite
// import tray_manager
import uni_links_desktop
import url_launcher_macos
import wakelock_plus
import window_manager
import window_size
import texture_rgba_renderer

// Global state for relative mouse mode
// All properties and methods must be accessed on the main thread since they
// interact with NSEvent monitors, CoreGraphics APIs, and Flutter channels.
// Note: We avoid @MainActor to maintain macOS 10.14 compatibility.
class RelativeMouseState {
    static let shared = RelativeMouseState()

    var enabled = false
    var eventMonitor: Any?
    var deltaChannel: FlutterMethodChannel?
    var accumulatedDeltaX: CGFloat = 0
    var accumulatedDeltaY: CGFloat = 0

    private init() {}
}

// MYDESK_NATIVE: native AppKit pieces driven from Flutter (custom/macos/md_native.swift).
// Channel "mydesk/native" is registered for the main window and every
// multi-window engine (remote sessions, file transfer).
enum MdNative {
    static func register(_ registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "mydesk/native", binaryMessenger: registrar.messenger)
        channel.setMethodCallHandler { call, result in
            switch call.method {
            case "popUpMenu":
                guard let args = call.arguments as? [String: Any],
                      let view = registrar.view else {
                    result(nil)
                    return
                }
                // Return to the run loop first so the click that opened the
                // menu finishes before AppKit starts tracking.
                DispatchQueue.main.async {
                    // The window may have closed meanwhile.
                    guard view.window != nil else { result(nil); return }
                    result(MdNativeMenu.popUp(args, in: view))
                }
            case "titleBarDoubleClick":
                guard let window = registrar.view?.window else {
                    result(nil)
                    return
                }
                // System Settings > Desktop & Dock > double-click a title bar.
                switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
                case "Minimize":
                    window.performMiniaturize(nil)
                case "None":
                    break
                default: // "Maximize" (zoom) and macOS 15's "Fill"
                    window.performZoom(nil)
                }
                result(window.isZoomed)
            case "shellAvailable":
                // SF Symbols (macOS 11+) draw the shell's icons.
                if #available(macOS 11.0, *) {
                    result(registrar.view?.window?.contentViewController is MdShellController)
                } else {
                    result(false)
                }
            case "settingsShow":
                guard MdSettingsWindow.owned(by: channel) else { result(false); return }
                MdSettingsWindow.show(call.arguments as? [String: Any] ?? [:], channel: channel,
                                      parent: registrar.view?.window)
                result(true)
            case "settingsUpdate":
                if MdSettingsWindow.owned(by: channel) {
                    MdSettingsWindow.shared?.update(call.arguments as? [String: Any] ?? [:])
                }
                result(nil)
            case "aboutPanel":
                let args = call.arguments as? [String: Any] ?? [:]
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                let credits = NSAttributedString(string: args["credits"] as? String ?? "", attributes: [
                    .font: NSFont.systemFont(ofSize: 11),
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .paragraphStyle: paragraph,
                ])
                NSApp.activate(ignoringOtherApps: true)
                NSApp.orderFrontStandardAboutPanel(options: [
                    .applicationName: args["name"] as? String ?? "",
                    .applicationVersion: args["version"] as? String ?? "",
                    .version: "",
                    .credits: credits,
                ])
                result(true)
            case "sheetShow":
                // Any window of this engine (main window, session windows).
                // Symbols in the form need macOS 11.
                guard #available(macOS 11.0, *) else { result(false); return }
                result(MdFormSheet.show(call.arguments as? [String: Any] ?? [:], channel: channel,
                                        parent: registrar.view?.window))
            case "sheetUpdate":
                MdFormSheet.update(call.arguments as? [String: Any] ?? [:], channel: channel)
                result(nil)
            case "sheetClose":
                MdFormSheet.close((call.arguments as? [String: Any])?["sheet"], channel: channel)
                result(true)
            case "mainWindowFront":
                registrar.view?.window?.makeKeyAndOrderFront(nil)
                result(nil)
            case "shellImage":
                (registrar.view?.window?.contentViewController as? MdShellController)?
                    .setImage(call.arguments as? [String: Any])
                result(nil)
            case "shellUpdate":
                guard let shell = registrar.view?.window?.contentViewController as? MdShellController else {
                    result(false)
                    return
                }
                shell.update(call.arguments as? [String: Any], channel: channel)
                result(true)
            case "alert":
                guard let args = call.arguments as? [String: Any],
                      let window = registrar.view?.window else {
                    result(nil)
                    return
                }
                // On top of a form sheet, if one is up; behind an alert
                // that is already showing (one alert per window at a time).
                MdNativeAlert.show(args, in: window) { result($0) }
            case "dismissAlerts":
                if let window = registrar.view?.window {
                    MdNativeAlert.dismiss(in: window,
                                          ids: (call.arguments as? [String: Any])?["ids"] as? [String])
                }
                result(nil)
            default:
                result(FlutterMethodNotImplemented)
            }
        }
    }
}

/// Builds an NSMenu from the Flutter menu tree and pops it up next to an
/// anchor rect (Flutter logical coordinates, origin top-left of the view).
/// Returns the chosen item id, or nil when dismissed.
final class MdNativeMenu: NSObject {
    private var chosen: Int?

    static func popUp(_ args: [String: Any], in view: NSView) -> Int? {
        guard let items = args["items"] as? [[String: Any]],
              let rect = args["anchor"] as? [Double], rect.count == 4 else {
            return nil
        }
        let target = MdNativeMenu()
        let menu = target.build(items)
        // Flutter rect: left, top, right, bottom.
        let left = CGFloat(rect[0])
        let right = CGFloat(rect[2]), bottom = CGFloat(rect[3])
        let gap = CGFloat((args["gap"] as? Double) ?? 3)
        let alignRight = (args["align"] as? String) == "right"
        let x = alignRight ? right - menu.size.width : left
        let y = bottom + gap
        let point = view.isFlipped
            ? NSPoint(x: x, y: y)
            : NSPoint(x: x, y: view.bounds.height - y)
        menu.popUp(positioning: nil, at: point, in: view)
        return target.chosen
    }

    /// Pops a menu up below [view] and returns the chosen id.
    static func popUp(_ items: [[String: Any]], below view: NSView, alignLeft: Bool) -> Int? {
        let target = MdNativeMenu()
        let menu = target.build(items)
        let x = alignLeft ? 0 : view.bounds.width - menu.size.width
        let y: CGFloat = view.isFlipped ? view.bounds.height + 4 : -4
        menu.popUp(positioning: nil, at: NSPoint(x: x, y: y), in: view)
        return target.chosen
    }

    @objc private func pick(_ sender: NSMenuItem) {
        chosen = sender.tag
    }

    private func build(_ nodes: [[String: Any]]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let font = NSFont.menuFont(ofSize: 0)
        // Right-aligned hints (resolutions, 推荐, shortcuts) share one tab stop.
        let small = NSFont.menuFont(ofSize: NSFont.smallSystemFontSize)
        var titleWidth: CGFloat = 0, hintWidth: CGFloat = 0, subtitleWidth: CGFloat = 0
        for node in nodes where node["t"] as? String == "item" {
            titleWidth = max(titleWidth, width(node["label"] as? String ?? "", font))
            if let hint = node["hint"] as? String, Self.shortcut(hint) == nil {
                hintWidth = max(hintWidth, width(hint, font))
            }
            if let subtitle = node["subtitle"] as? String {
                subtitleWidth = max(subtitleWidth, width(subtitle, small))
            }
        }
        let tabStop = max(titleWidth + 28 + hintWidth, subtitleWidth)
        for node in nodes {
            switch node["t"] as? String {
            case "sep":
                menu.addItem(.separator())
            case "header":
                let label = node["label"] as? String ?? ""
                if #available(macOS 14.0, *) {
                    menu.addItem(.sectionHeader(title: label))
                } else {
                    let item = NSMenuItem(title: label, action: nil, keyEquivalent: "")
                    item.isEnabled = false
                    item.attributedTitle = NSAttributedString(string: label, attributes: [
                        .font: NSFont.boldSystemFont(ofSize: NSFont.smallSystemFontSize),
                        .foregroundColor: NSColor.secondaryLabelColor,
                    ])
                    menu.addItem(item)
                }
            case "sub":
                let item = NSMenuItem(title: node["label"] as? String ?? "", action: nil, keyEquivalent: "")
                item.submenu = build(node["children"] as? [[String: Any]] ?? [])
                menu.addItem(item)
            default:
                menu.addItem(self.item(node, font: font, tabStop: tabStop))
            }
        }
        return menu
    }

    private func item(_ node: [String: Any], font: NSFont, tabStop: CGFloat) -> NSMenuItem {
        let label = node["label"] as? String ?? ""
        let item = NSMenuItem(title: label, action: #selector(pick(_:)), keyEquivalent: "")
        item.target = self
        item.tag = node["id"] as? Int ?? -1
        item.isEnabled = node["enabled"] as? Bool ?? true
        if node["checked"] as? Bool == true { item.state = .on }
        if let symbol = node["symbol"] as? String, #available(macOS 11.0, *) {
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
            // macOS 27 hides menu images unless asked (UU Mac shows them).
            // KVC keeps this building with SDKs that predate the property.
            let visibility = Selector(("setPreferredImageVisibility:"))
            if item.responds(to: visibility) {
                item.setValue(1, forKey: "preferredImageVisibility")
            }
        }
        var hint = node["hint"] as? String
        // Shortcuts use the native key-equivalent column (display only: the
        // menu is not in the main menu, so they fire nothing on their own).
        if let hint = hint, let (key, modifiers) = Self.shortcut(hint) {
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = modifiers
        }
        if let value = hint, Self.shortcut(value) != nil { hint = nil }
        let destructive = node["destructive"] as? Bool == true
        if hint != nil || destructive {
            let paragraph = NSMutableParagraphStyle()
            paragraph.tabStops = [NSTextTab(textAlignment: .right, location: tabStop)]
            let title = NSMutableAttributedString(string: label, attributes: [
                .font: font,
                .paragraphStyle: paragraph,
            ])
            if destructive {
                title.addAttribute(.foregroundColor, value: NSColor.systemRed,
                                   range: NSRange(location: 0, length: title.length))
            }
            if let hint = hint {
                title.append(NSAttributedString(string: "\t" + hint, attributes: [
                    .font: font,
                    .paragraphStyle: paragraph,
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]))
            }
            item.attributedTitle = title
        }
        if let subtitle = node["subtitle"] as? String {
            if #available(macOS 14.4, *) {
                item.subtitle = subtitle
            } else {
                let title = NSMutableAttributedString(string: label + "\n", attributes: [.font: font])
                title.append(NSAttributedString(string: subtitle, attributes: [
                    .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]))
                item.attributedTitle = title
            }
        }
        return item
    }

    /// "⌃⌥⇧⌘" symbols followed by one key, e.g. "⌥⌘N" or "⌃⌘←".
    static func shortcut(_ hint: String) -> (String, NSEvent.ModifierFlags)? {
        let symbols: [Character: NSEvent.ModifierFlags] = [
            "⌃": .control, "⌥": .option, "⇧": .shift, "⌘": .command,
        ]
        var modifiers: NSEvent.ModifierFlags = []
        var rest = Substring(hint)
        while let first = rest.first, let flag = symbols[first] {
            modifiers.insert(flag)
            rest = rest.dropFirst()
        }
        guard !modifiers.isEmpty, rest.count == 1, let key = rest.first else { return nil }
        let arrows: [Character: Int] = [
            "←": NSLeftArrowFunctionKey, "→": NSRightArrowFunctionKey,
            "↑": NSUpArrowFunctionKey, "↓": NSDownArrowFunctionKey,
        ]
        if let code = arrows[key], let scalar = UnicodeScalar(code) {
            return (String(Character(scalar)), modifiers)
        }
        guard key.isLetter || key.isNumber || key.isPunctuation else { return nil }
        return (String(key).lowercased(), modifiers)
    }

    private func width(_ text: String, _ font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
}
/// A window-modal NSAlert sheet: buttons (first = default/Return), optional
/// checkbox, text field and a countdown on one button. Replies
/// {"button": index (-1 when dismissed programmatically), "text", "checked"}.
final class MdNativeAlert: NSObject {
    /// Per main/session window: the alert showing and the ones waiting.
    /// Queueing (instead of stacking alert on alert) lets one tab's alert be
    /// dismissed without taking another tab's prompt with it.
    private final class Lane {
        var current: MdNativeAlert?
        var waiting: [MdNativeAlert] = []
        var closing = false
        var observer: NSObjectProtocol?

        deinit {
            if let observer = observer { NotificationCenter.default.removeObserver(observer) }
        }
    }

    private static var lanes: [ObjectIdentifier: Lane] = [:]
    private let alert = NSAlert()
    private var alertId = ""
    private var field: NSTextField?
    private var timer: Timer?
    private var done: (([String: Any]) -> Void)?
    private var dismissed = false
    private var startCountdown: (() -> Void)?

    static func show(_ args: [String: Any], in window: NSWindow,
                     done: @escaping ([String: Any]) -> Void) {
        let sheet = MdNativeAlert()
        sheet.alertId = args["id"] as? String ?? ""
        sheet.done = done
        sheet.configure(args)
        let key = ObjectIdentifier(window)
        let lane: Lane
        if let existing = lanes[key] {
            lane = existing
        } else {
            lane = Lane()
            lanes[key] = lane
            // The window goes away: answer everything still waiting.
            lane.observer = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { _ in
                lane.closing = true
                for waiting in lane.waiting { waiting.finish(button: -1) }
                lane.waiting.removeAll()
                if let current = lane.current, let parent = current.alert.window.sheetParent {
                    current.dismissed = true
                    parent.endSheet(current.alert.window, returnCode: .abort)
                }
                if lane.current == nil { lanes[key] = nil }
            }
        }
        if lane.closing {
            sheet.finish(button: -1)
        } else if lane.current == nil {
            present(sheet, lane: lane, key: key, root: window)
        } else {
            lane.waiting.append(sheet)
        }
    }

    private static func present(_ sheet: MdNativeAlert, lane: Lane, key: ObjectIdentifier,
                                root: NSWindow) {
        lane.current = sheet
        // On top of a form sheet, if one is up.
        var target = root
        while let attached = target.attachedSheet { target = attached }
        sheet.alert.beginSheetModal(for: target) { [weak root] response in
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            sheet.finish(button: sheet.dismissed ? -1 : index)
            // Let AppKit finish taking this sheet down before the next one
            // looks for its parent (a form below may be closing too).
            DispatchQueue.main.async {
                if lane.current === sheet { lane.current = nil }
                guard lane.current == nil else { return }
                if let root = root, !lane.closing, !lane.waiting.isEmpty {
                    present(lane.waiting.removeFirst(), lane: lane, key: key, root: root)
                } else {
                    for waiting in lane.waiting { waiting.finish(button: -1) }
                    lane.waiting.removeAll()
                    if lanes[key] === lane { lanes[key] = nil }
                }
            }
        }
        if let field = sheet.field {
            sheet.alert.window.makeFirstResponder(field)
        }
        // Countdowns run only while the alert shows.
        sheet.startCountdown?()
        sheet.startCountdown = nil
    }

    /// Replies once: the button index, or -1 when dismissed by code.
    private func finish(button index: Int) {
        timer?.invalidate()
        timer = nil
        guard let done = done else { return }
        self.done = nil
        done([
            "button": alert.buttons.indices.contains(index) ? index : -1,
            "text": field?.stringValue ?? "",
            "checked": alert.suppressionButton?.state == .on,
        ])
    }

    /// Dismisses [ids] (all when nil) in [window]: waiting ones are dropped,
    /// the showing one ends and the next waiting one takes its place.
    static func dismiss(in window: NSWindow, ids: [String]?) {
        guard let lane = lanes[ObjectIdentifier(window)] else { return }
        let matches = { (sheet: MdNativeAlert) in ids.map { $0.contains(sheet.alertId) } ?? true }
        lane.waiting.removeAll { sheet in
            guard matches(sheet) else { return false }
            sheet.finish(button: -1)
            return true
        }
        if let current = lane.current, matches(current), !current.dismissed {
            current.dismissed = true
            current.timer?.invalidate()
            if let parent = current.alert.window.sheetParent {
                parent.endSheet(current.alert.window, returnCode: .abort)
            }
        }
    }

    private func configure(_ args: [String: Any]) {
        alert.messageText = args["title"] as? String ?? ""
        alert.informativeText = args["message"] as? String ?? ""
        switch args["style"] as? String {
        case "warning": alert.alertStyle = .warning
        case "critical": alert.alertStyle = .critical
        default: alert.alertStyle = .informational
        }
        let titles = args["buttons"] as? [String] ?? ["OK"]
        for title in titles { alert.addButton(withTitle: title) }
        if let cancel = args["cancel"] as? Int, alert.buttons.indices.contains(cancel) {
            alert.buttons[cancel].keyEquivalent = "\u{1b}"
        }
        if let destructive = args["destructive"] as? Int, alert.buttons.indices.contains(destructive),
           #available(macOS 11.0, *) {
            alert.buttons[destructive].hasDestructiveAction = true
        }
        if let checkbox = args["checkbox"] as? String {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = checkbox
            alert.suppressionButton?.state = args["checked"] as? Bool == true ? .on : .off
        }
        if let input = args["input"] as? [String: Any] {
            let secure = input["secure"] as? Bool == true
            let field = secure
                ? NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 22))
                : NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 22))
            field.placeholderString = input["placeholder"] as? String
            field.stringValue = input["value"] as? String ?? ""
            alert.accessoryView = field
            self.field = field
        }
        if let countdown = args["countdown"] as? [String: Any],
           let index = countdown["index"] as? Int, titles.indices.contains(index),
           alert.buttons.indices.contains(index),
           let seconds = countdown["seconds"] as? Int, seconds > 0 {
            let button = alert.buttons[index]
            let auto = countdown["auto"] as? Bool == true
            button.title = "\(titles[index]) (\(seconds)s)"
            startCountdown = { [weak self] in self?.runCountdown(button, titles[index], seconds, auto) }
        }
    }

    private func runCountdown(_ button: NSButton, _ title: String, _ start: Int, _ auto: Bool) {
        var seconds = start
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self, weak button] timer in
            guard let button = button else { timer.invalidate(); return }
            seconds -= 1
            if seconds > 0 {
                button.title = "\(title) (\(seconds)s)"
                return
            }
            timer.invalidate()
            button.title = title
            if auto, self != nil { button.performClick(nil) }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
}
// MyDesk native main-window shell (macOS), injected after md_native.swift.
//
// The main window's content is MdShellController: a native sidebar (240 wide,
// full height) and top bar (52 high) laid out BESIDE the Flutter view, never
// over it, so clicks always reach what is drawn. Flutter keeps the page body
// and sends the shell's state ("shellUpdate"); clicks come back as
// "shellEvent" {type, id?, value?}. Until Flutter turns the shell on, the
// Flutter view fills the window exactly as before.
// Metrics are UU Mac 4.50's main window (sidebar F9F9F9, 36-pitch rows,
// 224×34 E5E5E5 selection, 50×20 status pill, 38-high toolbar capsule).

private extension NSColor {
    convenience init(md hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

private enum MdShellStyle {
    static let sidebarWidth: CGFloat = 240
    static let barHeight: CGFloat = 52
    static let sidebarBg = NSColor(md: 0xF9F9F9)
    static let selected = NSColor(md: 0xE5E5E5)
    static let hover = NSColor(md: 0xEDEDED)
    static let divider = NSColor(md: 0xF3F3F3)
    static let text = NSColor(md: 0x262626)
    static let textSecondary = NSColor(md: 0x606266)
    static let textMuted = NSColor(md: 0x8A8D91)
    static let accent = NSColor(md: 0x3A7BFC)
    static let accentSoft = NSColor(md: 0xDEEAFF)
    static let online = NSColor(md: 0x33DD36)
    static let offlineTile = NSColor(md: 0xB0B3B8)

    static func symbol(_ name: String, _ size: CGFloat, weight: NSFont.Weight = .regular,
                       fallback: String? = nil) -> NSImage? {
        guard #available(macOS 11.0, *) else { return nil }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
            ?? fallback.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        return image?.withSymbolConfiguration(.init(pointSize: size, weight: weight))
    }

    static func label(_ text: String, _ font: NSFont, _ color: NSColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = font
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        field.cell?.truncatesLastVisibleLine = true
        return field
    }
}

/// Views of the shell move the window on a drag over empty space, and a
/// double click there does what the system title-bar setting says.
private class MdDragView: NSView {
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": window?.performMiniaturize(nil)
            case "None": break
            default: window?.performZoom(nil)
            }
            return
        }
        window?.performDrag(with: event)
    }
}

/// A clickable area with hover tracking and a hand cursor.
private class MdHotView: NSView {
    var onClick: (() -> Void)?
    var onHover: ((Bool) -> Void)?
    private(set) var hovering = false
    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; onHover?(true) }
    override func mouseExited(with event: NSEvent) { hovering = false; onHover?(false) }
    override func resetCursorRects() {
        if onClick != nil { addCursorRect(bounds, cursor: .pointingHand) }
    }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}

final class MdShellController: NSViewController {
    private let flutter: NSViewController
    private let sidebar = MdShellSidebar()
    private let bar = MdShellBar()
    private let barLine = NSView()
    /// Native page under the (then transparent) Flutter view.
    fileprivate let pageHost = MdPageHost()
    private var page: MdNativePage?
    private var on = false
    fileprivate weak var channel: FlutterMethodChannel?
    fileprivate var blocked = false
    /// Images Flutter handed over once ("shellImage"), by name: key + image.
    private var images: [String: (key: String, image: NSImage)] = [:]
    private var blurred: [String: NSImage] = [:]

    func setImage(_ args: [String: Any]?) {
        guard let args = args, let key = args["key"] as? String, let name = args["name"] as? String,
              let data = (args["bytes"] as? FlutterStandardTypedData)?.data,
              let image = NSImage(data: data) else { return }
        images[name] = (key, image)
        blurred[key] = nil
    }

    fileprivate func image(_ key: String?) -> NSImage? {
        guard let key = key else { return nil }
        return images.values.first { $0.key == key }?.image
    }

    /// [key]'s image blurred like Flutter's ImageFilter.blur(10, 10).
    fileprivate func blurredImage(_ key: String?) -> NSImage? {
        guard let key = key, let source = image(key) else { return nil }
        if let done = blurred[key] { return done }
        guard let cg = source.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
        let input = CIImage(cgImage: cg)
        filter.setValue(input.clampedToExtent(), forKey: kCIInputImageKey)
        // The preview shows the image at roughly a third of its pixels.
        filter.setValue(10 * max(1, CGFloat(cg.width) / 600), forKey: kCIInputRadiusKey)
        guard let output = filter.outputImage?.cropped(to: input.extent),
              let rendered = CIContext().createCGImage(output, from: input.extent) else { return nil }
        let image = NSImage(cgImage: rendered, size: source.size)
        blurred = blurred.filter { k, _ in images.values.contains { $0.key == k } }
        blurred[key] = image
        return image
    }

    /// Called from MainFlutterWindow.awakeFromNib in place of using the
    /// FlutterViewController as the window's content directly.
    static func wrap(_ flutter: NSViewController) -> NSViewController {
        MdShellController(flutter)
    }

    private init(_ flutter: NSViewController) {
        self.flutter = flutter
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        let root = MdShellRoot()
        root.controller = self
        view = root
        addChild(flutter)
        pageHost.isHidden = true
        root.addSubview(pageHost)
        root.addSubview(flutter.view)
        for part in [sidebar, bar, barLine] as [NSView] {
            part.isHidden = true
            root.addSubview(part)
        }
        barLine.wantsLayer = true
        barLine.layer?.backgroundColor = MdShellStyle.divider.cgColor
        sidebar.shell = self
        bar.shell = self
    }

    fileprivate func layoutParts() {
        let bounds = view.bounds
        guard on else {
            flutter.view.frame = bounds
            return
        }
        let side = MdShellStyle.sidebarWidth, top = MdShellStyle.barHeight
        sidebar.frame = NSRect(x: 0, y: 0, width: side, height: bounds.height)
        bar.frame = NSRect(x: side, y: 0, width: bounds.width - side, height: top - 1)
        barLine.frame = NSRect(x: side, y: top - 1, width: bounds.width - side, height: 1)
        flutter.view.frame = NSRect(x: side, y: top, width: bounds.width - side,
                                    height: max(0, bounds.height - top))
        pageHost.frame = flutter.view.frame
    }

    /// Clicks over a native page go to it, not to the transparent Flutter
    /// view above, unless a Flutter dialog/popover (and its barrier) is up.
    fileprivate var passThrough: Bool { on && !pageHost.isHidden && !blocked }

    func update(_ state: [String: Any]?, channel: FlutterMethodChannel) {
        self.channel = channel
        let state = state ?? [:]
        let enable = state["on"] as? Bool == true
        if enable != on {
            on = enable
            [sidebar, bar, barLine].forEach { $0.isHidden = !enable }
        }
        blocked = state["blocked"] as? Bool == true
        // Flutter's modal barrier only covers its own view: dim the native
        // parts the same way while a dialog is up.
        let dim = enable ? (state["dim"] as? Double ?? 0) : 0
        sidebar.dimLayer(dim)
        bar.dimLayer(dim)
        setPage(enable ? state["page"] as? [String: Any] : nil)
        if enable {
            sidebar.update(state)
            bar.update(state["bar"] as? [String: Any] ?? [:], tools: state["tools"] as? [[String: Any]] ?? [])
        }
        layoutParts()
    }

    private func setPage(_ state: [String: Any]?) {
        guard let state = state, let kind = state["kind"] as? String else {
            pageHost.isHidden = true
            return
        }
        if page?.kind != kind {
            page?.removeFromSuperview()
            let made: MdNativePage
            switch kind {
            case "device": made = MdDevicePage()
            case "favorites": made = MdFavoritesPage()
            case "assist": made = MdAssistPage()
            case "account": made = MdAccountPage()
            default: made = MdAllDevicesPage()
            }
            made.shell = self
            made.frame = pageHost.bounds
            made.autoresizingMask = [.width, .height]
            pageHost.addSubview(made)
            page = made
        }
        // Flutter paints nothing over a native page, only dialogs/toasts.
        if let flutter = flutter as? FlutterViewController, flutter.backgroundColor != .clear {
            flutter.backgroundColor = .clear
        }
        page?.update(state)
        pageHost.isHidden = false
    }

    fileprivate func send(_ type: String, _ id: String? = nil, _ value: Any? = nil) {
        guard !blocked else { return }
        var args: [String: Any] = ["type": type]
        if let id = id { args["id"] = id }
        if let value = value { args["value"] = value }
        channel?.invokeMethod("shellEvent", arguments: args)
    }
}

private final class MdShellRoot: NSView {
    weak var controller: MdShellController?
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        controller?.layoutParts()
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        if let controller = controller, controller.passThrough {
            let local = convert(point, from: superview)
            if controller.pageHost.frame.contains(local) {
                return controller.pageHost.hitTest(local)
            }
        }
        return super.hitTest(point)
    }
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        controller?.layoutParts()
    }
}

/// A black overlay on top of a shell part, matching Flutter's barrier.
private class MdDimmable: MdDragView {
    private let overlay = CALayer()
    func dimLayer(_ alpha: Double) {
        wantsLayer = true
        if overlay.superlayer == nil {
            overlay.backgroundColor = NSColor.black.cgColor
            overlay.zPosition = 1000
            layer?.addSublayer(overlay)
        }
        overlay.frame = bounds
        overlay.opacity = Float(alpha)
    }
    override func layout() {
        super.layout()
        if overlay.superlayer != nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            overlay.frame = bounds
            CATransaction.commit()
        }
    }
}

// MARK: - Sidebar

private final class MdShellSidebar: MdDimmable {
    weak var shell: MdShellController?
    private let scroll = NSScrollView()
    private let list = MdFlippedView()
    private var cards: [NSView] = []
    private var signature = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = MdShellStyle.sidebarBg.cgColor
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = list
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(_ state: [String: Any]) {
        // Rebuild only when something shown changed.
        let parts: [Any] = [state["sections"] ?? [], state["banner"] ?? 0, state["notice"] ?? 0]
        let data = (try? JSONSerialization.data(withJSONObject: parts, options: [.sortedKeys])) ?? Data()
        let key = String(decoding: data, as: UTF8.self)
        guard key != signature else { return }
        signature = key
        cards.forEach { $0.removeFromSuperview() }
        cards = []
        if let banner = state["banner"] as? [String: Any] {
            cards.append(MdBannerCard(banner) { [weak self] in self?.shell?.send("banner") })
        }
        if let notice = state["notice"] as? [String: Any] {
            cards.append(MdNoticeCard(notice) { [weak self] id in self?.shell?.send("notice", id) })
        }
        cards.forEach(addSubview)
        rebuildList(state["sections"] as? [[String: Any]] ?? [])
        needsLayout = true
    }

    private func rebuildList(_ sections: [[String: Any]]) {
        list.subviews.forEach { $0.removeFromSuperview() }
        var y: CGFloat = 0
        for section in sections {
            let id = section["id"] as? String ?? ""
            let open = section["open"] as? Bool ?? true
            let header = MdSectionRow(section, open: open)
            header.onClick = { [weak self] in self?.shell?.send("toggle", id) }
            header.frame = NSRect(x: 0, y: y, width: MdShellStyle.sidebarWidth, height: 36)
            list.addSubview(header)
            y += 36
            guard open else { continue }
            for item in section["items"] as? [[String: Any]] ?? [] {
                let row = MdItemRow(item)
                let itemId = item["id"] as? String ?? ""
                row.onClick = { [weak self] in self?.shell?.send("nav", itemId) }
                row.frame = NSRect(x: 0, y: y, width: MdShellStyle.sidebarWidth, height: 36)
                list.addSubview(row)
                y += 36
            }
        }
        list.frame = NSRect(x: 0, y: 0, width: MdShellStyle.sidebarWidth, height: y + 16)
    }

    override func layout() {
        super.layout()
        // UU: the first header sits right under the 52-high title area.
        var y = MdShellStyle.barHeight
        for card in cards {
            let height = (card as? MdCard)?.height(for: bounds.width - 20) ?? 60
            card.frame = NSRect(x: 10, y: y + 4, width: bounds.width - 20, height: height)
            y = card.frame.maxY + 4
        }
        scroll.frame = NSRect(x: 0, y: y, width: bounds.width, height: max(0, bounds.height - y))
    }
}

private final class MdFlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class MdSectionRow: MdHotView {
    private let chevron = NSImageView()

    init(_ section: [String: Any], open: Bool) {
        super.init(frame: .zero)
        let icon = NSImageView(frame: NSRect(x: 15, y: 8, width: 20, height: 20))
        icon.image = MdShellStyle.symbol(section["symbol"] as? String ?? "square", 15,
                                         fallback: section["fallback"] as? String)
        icon.contentTintColor = MdShellStyle.text
        addSubview(icon)
        let title = MdShellStyle.label(section["title"] as? String ?? "",
                                       .systemFont(ofSize: 14, weight: .medium), MdShellStyle.text)
        title.frame = NSRect(x: 42, y: 8, width: 163, height: 19)
        addSubview(title)
        chevron.frame = NSRect(x: 211, y: 11, width: 14, height: 14)
        chevron.image = MdShellStyle.symbol(open ? "chevron.up" : "chevron.down", 10, weight: .semibold)
        chevron.contentTintColor = MdShellStyle.text
        addSubview(chevron)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

private final class MdItemRow: MdHotView {
    private let selected: Bool
    private let background = NSView()

    init(_ item: [String: Any]) {
        selected = item["selected"] as? Bool == true
        super.init(frame: .zero)
        background.frame = NSRect(x: 8, y: 1, width: 224, height: 34)
        background.wantsLayer = true
        background.layer?.cornerRadius = 6
        addSubview(background)
        paint()
        onHover = { [weak self] _ in self?.paint() }

        let kind = item["kind"] as? String ?? "device"
        let online = item["online"] as? Bool == true
        if kind == "device", online {
            let dot = NSView(frame: NSRect(x: 29, y: 15, width: 6, height: 6))
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 3
            dot.layer?.backgroundColor = MdShellStyle.online.cgColor
            addSubview(dot)
        }
        addSubview(Self.icon(item, kind: kind, online: online))

        let dimmed = item["dim"] as? Bool == true
        let label = MdShellStyle.label(item["label"] as? String ?? "",
                                       .systemFont(ofSize: 14, weight: dimmed ? .regular : .medium),
                                       dimmed ? MdShellStyle.textMuted : MdShellStyle.text)
        var right: CGFloat = 224
        if let count = item["badge"] as? Int, count > 0 {
            let badge = MdBadge(count)
            badge.toolTip = item["badgeTooltip"] as? String
            let size = badge.fittingSize
            badge.frame = NSRect(x: right - size.width, y: 9, width: size.width, height: 18)
            addSubview(badge)
            right = badge.frame.minX - 6
        }
        label.frame = NSRect(x: 70, y: 8, width: right - 70, height: 20)
        label.toolTip = item["tooltip"] as? String
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func paint() {
        let color: NSColor? = selected ? MdShellStyle.selected : (hovering ? MdShellStyle.hover : nil)
        background.layer?.backgroundColor = color?.cgColor
    }

    /// UU: 22-point platform tiles at x 42; blue when online, grey when not.
    private static func icon(_ item: [String: Any], kind: String, online: Bool) -> NSView {
        let frame = NSRect(x: 42, y: 7, width: 22, height: 22)
        switch kind {
        case "grid":
            let view = NSImageView(frame: frame)
            view.image = MdShellStyle.symbol("square.grid.2x2.fill", 17)
            view.contentTintColor = MdShellStyle.accent
            return view
        default:
            let tile = NSView(frame: frame.insetBy(dx: 1, dy: 1))
            tile.wantsLayer = true
            tile.layer?.cornerRadius = 5
            tile.layer?.backgroundColor = (kind == "device" && !online
                ? MdShellStyle.offlineTile : MdShellStyle.accent).cgColor
            let glyph = NSImageView(frame: NSRect(x: 2, y: 2, width: 16, height: 16))
            glyph.image = MdShellStyle.symbol(item["symbol"] as? String ?? "desktopcomputer", 11,
                                              weight: .semibold, fallback: item["fallback"] as? String)
            glyph.contentTintColor = .white
            tile.addSubview(glyph)
            return tile
        }
    }
}

/// 「被控中」 count next to a device someone is controlling right now.
private final class MdBadge: NSView {
    private let stack: NSStackView

    init(_ count: Int) {
        let icon = NSImageView()
        icon.image = MdShellStyle.symbol("rectangle.on.rectangle", 9, weight: .semibold)
        icon.contentTintColor = MdShellStyle.accent
        let text = MdShellStyle.label("\(count)", .systemFont(ofSize: 11, weight: .semibold), MdShellStyle.accent)
        stack = NSStackView(views: [icon, text])
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 5, bottom: 0, right: 5)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = MdShellStyle.accentSoft.cgColor
        layer?.cornerRadius = 9
        addSubview(stack)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var fittingSize: NSSize { NSSize(width: stack.fittingSize.width, height: 18) }
    override func layout() {
        super.layout()
        stack.frame = bounds
    }
}

private class MdCard: MdHotView {
    func height(for width: CGFloat) -> CGFloat { 60 }
}

/// 「本机被控中」 banner at the top of the sidebar; a click expands it.
private final class MdBannerCard: MdCard {
    private let gradient = CAGradientLayer()

    init(_ banner: [String: Any], onTap: @escaping () -> Void) {
        super.init(frame: .zero)
        onClick = onTap
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        gradient.colors = [NSColor(md: 0x2678F6).cgColor, NSColor(md: 0x5397FF).cgColor]
        gradient.startPoint = CGPoint(x: 0, y: 1)
        gradient.endPoint = CGPoint(x: 1, y: 0)
        layer?.addSublayer(gradient)
        let watermark = NSImageView()
        watermark.image = MdShellStyle.symbol("display", 44)
        watermark.contentTintColor = NSColor.white.withAlphaComponent(0.13)
        watermark.identifier = NSUserInterfaceItemIdentifier("mark")
        addSubview(watermark)
        let title = MdShellStyle.label(banner["title"] as? String ?? "", .systemFont(ofSize: 15.5, weight: .bold), .white)
        title.identifier = NSUserInterfaceItemIdentifier("title")
        addSubview(title)
        let subtitle = MdShellStyle.label(banner["subtitle"] as? String ?? "", .systemFont(ofSize: 11.5),
                                          NSColor.white.withAlphaComponent(0.92))
        subtitle.identifier = NSUserInterfaceItemIdentifier("subtitle")
        addSubview(subtitle)
        let expand = NSImageView()
        expand.image = MdShellStyle.symbol("arrow.up.left.and.arrow.down.right", 11, weight: .semibold)
        expand.contentTintColor = .white
        expand.identifier = NSUserInterfaceItemIdentifier("expand")
        addSubview(expand)
        toolTip = banner["tooltip"] as? String
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func height(for width: CGFloat) -> CGFloat { 72 }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        CATransaction.commit()
        for view in subviews {
            switch view.identifier?.rawValue {
            case "mark": view.frame = NSRect(x: bounds.width - 54, y: bounds.height - 42, width: 58, height: 50)
            case "title": view.frame = NSRect(x: 14, y: 16, width: bounds.width - 50, height: 20)
            case "subtitle": view.frame = NSRect(x: 14, y: 42, width: bounds.width - 28, height: 15)
            case "expand": view.frame = NSRect(x: bounds.width - 32, y: 8, width: 24, height: 24)
            default: break
            }
        }
    }
}

/// 「后台服务需要更新」 notice with 立即更新 / 稍后.
private final class MdNoticeCard: MdCard {
    private let title: NSTextField
    private let body: NSTextField
    private let icon = NSImageView()
    private var buttons: [NSView] = []

    init(_ notice: [String: Any], onTap: @escaping (String) -> Void) {
        title = MdShellStyle.label(notice["title"] as? String ?? "", .systemFont(ofSize: 13, weight: .semibold),
                                   NSColor(md: 0x6B4200))
        body = NSTextField(wrappingLabelWithString: notice["body"] as? String ?? "")
        body.font = .systemFont(ofSize: 11.5)
        body.textColor = NSColor(md: 0x8A6420)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor(md: 0xFFF6E5).cgColor
        layer?.borderColor = NSColor(md: 0xF5DDB0).cgColor
        layer?.borderWidth = 1
        icon.image = MdShellStyle.symbol("arrow.down.circle", 13, weight: .semibold)
        icon.contentTintColor = NSColor(md: 0xB26B00)
        [icon, title, body].forEach(addSubview)
        let busy = notice["busy"] as? Bool == true
        for (id, primary) in [("reload", true), ("later", false)] {
            let label = notice[id] as? String ?? ""
            let button = MdPillButton(label, primary: primary, enabled: !busy)
            button.onClick = { onTap(id) }
            buttons.append(button)
            addSubview(button)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func resetCursorRects() {}

    override func height(for width: CGFloat) -> CGFloat {
        body.preferredMaxLayoutWidth = width - 24
        return 11 + 18 + 5 + ceil(body.fittingSize.height) + 9 + 26 + 10
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        icon.frame = NSRect(x: 12, y: 12, width: 16, height: 16)
        title.frame = NSRect(x: 33, y: 11, width: width - 45, height: 18)
        body.preferredMaxLayoutWidth = width - 24
        let bodyHeight = ceil(body.fittingSize.height)
        body.frame = NSRect(x: 12, y: 34, width: width - 24, height: bodyHeight)
        var x: CGFloat = 12
        for button in buttons {
            let size = button.fittingSize
            button.frame = NSRect(x: x, y: body.frame.maxY + 9, width: size.width, height: 26)
            x = button.frame.maxX + 6
        }
    }
}

private final class MdPillButton: MdHotView {
    private let text: NSTextField
    private let primary: Bool
    private let enabled: Bool

    init(_ label: String, primary: Bool, enabled: Bool) {
        self.primary = primary
        self.enabled = enabled
        text = MdShellStyle.label(label, .systemFont(ofSize: 12, weight: .semibold),
                                  primary ? .white : NSColor(md: 0x8A6420))
        text.alignment = .center
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 13
        addSubview(text)
        onHover = { [weak self] _ in self?.paint() }
        paint()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var fittingSize: NSSize { NSSize(width: ceil(text.fittingSize.width) + 22, height: 26) }

    override func layout() {
        super.layout()
        let height = text.fittingSize.height
        text.frame = NSRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
    }

    override func mouseUp(with event: NSEvent) {
        if enabled { super.mouseUp(with: event) }
    }

    override func resetCursorRects() {
        if enabled { super.resetCursorRects() }
    }

    private func paint() {
        let hot = hovering && enabled
        let color = primary
            ? NSColor(md: hot ? 0xD98A12 : 0xE8992A)
            : (hot ? NSColor.black.withAlphaComponent(0.08) : NSColor.clear)
        layer?.backgroundColor = color.withAlphaComponent(color.alphaComponent * (enabled ? 1 : 0.5)).cgColor
    }
}

// MARK: - Top bar

private final class MdShellBar: MdDimmable {
    weak var shell: MdShellController?
    private let pill = MdStatusPill()
    private let title = MdShellStyle.label("", .systemFont(ofSize: 16, weight: .semibold), MdShellStyle.text)
    private let more = NSButton()
    private var peerMenu: [[String: Any]]?
    private let cluster = MdToolCluster()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.cgColor
        more.bezelStyle = .recessed
        more.showsBorderOnlyWhileMouseInside = true
        more.imagePosition = .imageOnly
        more.image = Self.vertical(MdShellStyle.symbol("ellipsis", 14, weight: .bold))
        more.contentTintColor = MdShellStyle.textSecondary
        more.target = self
        more.action = #selector(openPeerMenu)
        [pill, title, more, cluster].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(_ bar: [String: Any], tools: [[String: Any]]) {
        let status = bar["status"] as? String
        pill.isHidden = status == nil
        if let status = status {
            pill.set(online: status == "online", text: bar["statusText"] as? String ?? "")
        }
        title.stringValue = bar["title"] as? String ?? ""
        title.textColor = bar["dim"] as? Bool == true ? MdShellStyle.textSecondary : MdShellStyle.text
        peerMenu = bar["peerMenu"] as? [[String: Any]]
        more.isHidden = peerMenu == nil
        more.toolTip = bar["peerMenuTooltip"] as? String
        cluster.shell = shell
        cluster.set(tools)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        // UU: pill 36 in (50×20 at y 16), title 11 after it, ⋮ after the
        // title; a page title alone starts 32 in.
        var x: CGFloat = pill.isHidden ? 32 : 36
        if !pill.isHidden {
            let width = pill.fittingSize.width
            pill.frame = NSRect(x: x, y: 16, width: width, height: 20)
            x = pill.frame.maxX + 11
        }
        let clusterWidth = cluster.fittingSize.width
        cluster.frame = NSRect(x: bounds.width - 7 - clusterWidth, y: 7, width: clusterWidth, height: 38)
        let maxTitle = cluster.frame.minX - 16 - x - (more.isHidden ? 0 : 34)
        let titleWidth = min(ceil(title.fittingSize.width), max(0, maxTitle))
        title.frame = NSRect(x: x, y: 15, width: titleWidth, height: 21)
        more.frame = NSRect(x: title.frame.maxX + 4, y: 13, width: 26, height: 26)
    }

    /// UU's ⋮: SF Symbols has only the horizontal ellipsis, so turn it.
    private static func vertical(_ image: NSImage?) -> NSImage? {
        guard let image = image else { return nil }
        let size = NSSize(width: image.size.height, height: image.size.width)
        let turned = NSImage(size: size, flipped: false) { rect in
            let transform = NSAffineTransform()
            transform.translateX(by: rect.width / 2, yBy: rect.height / 2)
            transform.rotate(byDegrees: 90)
            transform.concat()
            image.draw(in: NSRect(x: -image.size.width / 2, y: -image.size.height / 2,
                                  width: image.size.width, height: image.size.height))
            return true
        }
        turned.isTemplate = true
        return turned
    }

    @objc private func openPeerMenu() {
        guard let items = peerMenu, shell?.blocked == false else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let chosen = MdNativeMenu.popUp(items, below: self.more, alignLeft: true) else { return }
            self.shell?.send("peerMenu", nil, chosen)
        }
    }
}

private final class MdStatusPill: NSView {
    private let dot = NSView()
    private let text = MdShellStyle.label("", .systemFont(ofSize: 12, weight: .medium), MdShellStyle.textMuted)
    private var online = false
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.layer?.backgroundColor = MdShellStyle.online.cgColor
        [dot, text].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func set(online: Bool, text value: String) {
        self.online = online
        text.stringValue = value
        text.textColor = online ? .white : MdShellStyle.textMuted
        layer?.backgroundColor = NSColor(md: online ? 0x262626 : 0xEAEAEA).cgColor
        dot.isHidden = !online
        needsLayout = true
    }

    override var fittingSize: NSSize {
        NSSize(width: ceil(text.fittingSize.width) + (online ? 30 : 26), height: 20)
    }

    override func layout() {
        super.layout()
        let height = text.fittingSize.height
        let left: CGFloat = online ? 20 : 13
        dot.frame = NSRect(x: 10, y: 7, width: 6, height: 6)
        text.frame = NSRect(x: left, y: (bounds.height - height) / 2, width: bounds.width - left - 10, height: height)
    }
}

/// UU Mac's toolbar group: SF Symbol buttons in a 38-high capsule, Liquid
/// Glass on macOS 26+ (NSGlassEffectView), a plain grey capsule before.
private final class MdToolCluster: NSView {
    weak var shell: MdShellController?
    private let surface: NSView
    private let content = MdFlippedView()
    private var buttons: [NSButton] = []
    private var items: [[String: Any]] = []
    private static let button = NSSize(width: 36, height: 28)
    private static let gap: CGFloat = 8

    override init(frame: NSRect) {
        if let type = NSClassFromString("NSGlassEffectView") as? NSView.Type {
            surface = type.init(frame: .zero)
            surface.setValue(content, forKey: "contentView")
        } else {
            surface = content
            content.wantsLayer = true
            content.layer?.backgroundColor = NSColor(md: 0xF4F4F4).cgColor
            content.layer?.borderColor = NSColor(md: 0xE6E6E6).cgColor
            content.layer?.borderWidth = 1
        }
        super.init(frame: frame)
        addSubview(surface)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var fittingSize: NSSize {
        let n = CGFloat(items.count)
        return NSSize(width: n * Self.button.width + max(0, n - 1) * Self.gap + 2, height: 38)
    }

    func set(_ items: [[String: Any]]) {
        self.items = items
        if buttons.count != items.count {
            buttons.forEach { $0.removeFromSuperview() }
            buttons = items.indices.map { index in
                let button = NSButton(frame: .zero)
                button.bezelStyle = .recessed
                button.showsBorderOnlyWhileMouseInside = true
                button.imagePosition = .imageOnly
                button.target = self
                button.action = #selector(clicked(_:))
                button.tag = index
                content.addSubview(button)
                return button
            }
        }
        for (index, item) in items.enumerated() {
            let button = buttons[index]
            button.image = MdShellStyle.symbol(item["symbol"] as? String ?? "circle", 15,
                                               fallback: item["fallback"] as? String)
            button.contentTintColor = MdShellStyle.textSecondary
            button.toolTip = item["tooltip"] as? String
            setBadge(on: button, item["badge"] as? Bool == true)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        surface.frame = bounds
        if surface !== content {
            surface.setValue(bounds.height / 2, forKey: "cornerRadius")
        } else {
            content.layer?.cornerRadius = bounds.height / 2
            content.frame = bounds
        }
        let size = Self.button
        for (index, button) in buttons.enumerated() {
            button.frame = NSRect(x: 1 + CGFloat(index) * (size.width + Self.gap),
                                  y: ((bounds.height - size.height) / 2).rounded(),
                                  width: size.width, height: size.height)
        }
    }

    private func setBadge(on button: NSButton, _ shown: Bool) {
        let name = "md-badge"
        button.wantsLayer = true
        let existing = button.layer?.sublayers?.first { $0.name == name }
        if !shown {
            existing?.removeFromSuperlayer()
            return
        }
        guard existing == nil else { return }
        let dot = CALayer()
        dot.name = name
        dot.backgroundColor = NSColor(md: 0xE63E2A).cgColor
        dot.cornerRadius = 3.5
        dot.zPosition = 10
        dot.frame = NSRect(x: Self.button.width - 12, y: Self.button.height - 11, width: 7, height: 7)
        button.layer?.addSublayer(dot)
    }

    @objc private func clicked(_ sender: NSButton) {
        guard sender.tag < items.count, shell?.blocked == false else { return }
        let item = items[sender.tag]
        let id = item["id"] as? String ?? ""
        if let menu = item["menu"] as? [[String: Any]] {
            DispatchQueue.main.async { [weak self] in
                guard let chosen = MdNativeMenu.popUp(menu, below: sender, alignLeft: false) else { return }
                self?.shell?.send("tool", id, chosen)
            }
        } else {
            shell?.send("tool", id)
        }
    }
}

// MARK: - Native pages

private final class MdPageHost: NSView {
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.cgColor
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

private class MdNativePage: NSView {
    weak var shell: MdShellController?
    var kind: String { "" }
    override var isFlipped: Bool { true }
    func update(_ state: [String: Any]) {}
    func send(_ id: String, _ value: Any? = nil) { shell?.send("page", id, value) }
}

/// A vertically scrolling page whose content is rebuilt from the state.
private class MdScrollPage: MdNativePage {
    let scroll = NSScrollView()
    let content = MdFlippedView()
    private var signature = ""
    private var state: [String: Any] = [:]
    private var builtWidth: CGFloat = -1

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = content
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func update(_ state: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])) ?? Data()
        let key = String(decoding: data, as: UTF8.self)
        guard key != signature else { return }
        signature = key
        self.state = state
        rebuild()
    }

    fileprivate func rebuild() {
        guard bounds.width > 0 else { return }
        builtWidth = bounds.width
        content.subviews.forEach { $0.removeFromSuperview() }
        let height = build(state, width: bounds.width)
        content.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(height, scroll.contentSize.height))
    }

    /// Adds the page's views to [content]; returns the content height.
    func build(_ state: [String: Any], width: CGFloat) -> CGFloat { 0 }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        if builtWidth != bounds.width { rebuild() }
    }
}

/// A rounded card with hover (UU: FBFBFB, 1 pt EFEFEF border, radius 8).
private class MdCardView: MdHotView {
    var hoverColor: NSColor? = NSColor(md: 0xF5F5F5) { didSet { paint() } }
    var restColor = NSColor(md: 0xFBFBFB) { didSet { paint() } }
    var onDoubleClick: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(md: 0xEFEFEF).cgColor
        paint()
        onHover = { [weak self] _ in self?.paint() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func paint() {
        let hot = hovering && hoverColor != nil
        layer?.backgroundColor = (hot ? hoverColor! : restColor).cgColor
    }

    private var pendingClick: DispatchWorkItem?

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        guard let double = onDoubleClick else {
            if event.clickCount == 1 { onClick?() }
            return
        }
        // Like Flutter's onTap beside onDoubleTap: the single click waits
        // out the double-click interval so a double click is not also an
        // open (which would leave the page before the second click).
        pendingClick?.cancel()
        pendingClick = nil
        if event.clickCount >= 2 {
            if event.clickCount == 2 { double() }
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.pendingClick = nil
            self?.onClick?()
        }
        pendingClick = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
    }
}

/// Borderless 26×26 icon button with a hover pill.
private final class MdIconButton: MdHotView {
    private let image = NSImageView()

    init(symbol: String, size: CGFloat, tint: NSColor, tooltip: String? = nil) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        image.image = MdShellStyle.symbol(symbol, size)
        image.contentTintColor = tint
        addSubview(image)
        toolTip = tooltip
        onHover = { [weak self] hot in
            self?.layer?.backgroundColor = hot ? NSColor.black.withAlphaComponent(0.06).cgColor : nil
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        image.frame = bounds
    }
}

/// 全部设备: UU Mac's grouped device list (电脑 / 手机/平板).
private final class MdAllDevicesPage: MdScrollPage {
    override var kind: String { "allDevices" }

    override func build(_ state: [String: Any], width: CGFloat) -> CGFloat {
        let left: CGFloat = 40, cardWidth = width - 80
        var y: CGFloat = 24
        if let tip = state["tip"] as? [String: Any] {
            let card = tipCard(tip, width: cardWidth)
            card.frame.origin = NSPoint(x: left, y: y)
            content.addSubview(card)
            y = card.frame.maxY + 17
        }
        let groups = state["groups"] as? [[String: Any]] ?? []
        if groups.isEmpty, let empty = state["empty"] as? [String: Any] {
            let view = emptyView(empty, width: cardWidth)
            view.frame.origin = NSPoint(x: left, y: y + 60)
            content.addSubview(view)
            return view.frame.maxY + 28
        }
        for group in groups {
            let id = group["id"] as? String ?? ""
            let open = group["open"] as? Bool ?? true
            let header = groupHeader(group, open: open)
            header.frame = NSRect(x: left, y: y, width: 160, height: 24)
            header.onClick = { [weak self] in self?.send("group", id) }
            content.addSubview(header)
            y = header.frame.maxY + 12
            if open {
                for row in group["rows"] as? [[String: Any]] ?? [] {
                    let card = deviceRow(row, width: cardWidth)
                    card.frame.origin = NSPoint(x: left, y: y)
                    content.addSubview(card)
                    y += 64
                }
            }
            y += 4
        }
        return y + 24
    }

    private func tipCard(_ tip: [String: Any], width: CGFloat) -> NSView {
        let card = MdCardView()
        card.hoverColor = nil
        let icon = NSImageView(frame: NSRect(x: 16, y: 15, width: 16, height: 16))
        icon.image = MdShellStyle.symbol("info.circle.fill", 14)
        icon.contentTintColor = MdShellStyle.accent
        let title = MdShellStyle.label(tip["title"] as? String ?? "", .systemFont(ofSize: 14, weight: .semibold),
                                       MdShellStyle.text)
        title.frame = NSRect(x: 38, y: 14, width: width - 90, height: 19)
        let body = NSTextField(wrappingLabelWithString: tip["body"] as? String ?? "")
        body.font = .systemFont(ofSize: 12.5)
        body.textColor = MdShellStyle.textSecondary
        body.preferredMaxLayoutWidth = width - 90
        let bodyHeight = ceil(body.fittingSize.height)
        body.frame = NSRect(x: 38, y: 37, width: width - 90, height: bodyHeight)
        let close = MdIconButton(symbol: "xmark", size: 11, tint: MdShellStyle.textMuted,
                                 tooltip: tip["close"] as? String)
        close.frame = NSRect(x: width - 42, y: 11, width: 30, height: 24)
        close.onClick = { [weak self] in self?.send("tip") }
        [icon, title, body, close].forEach(card.addSubview)
        card.frame = NSRect(x: 0, y: 0, width: width, height: body.frame.maxY + 14)
        return card
    }

    private func groupHeader(_ group: [String: Any], open: Bool) -> MdHotView {
        let header = MdHotView()
        let chevron = NSImageView(frame: NSRect(x: 6, y: 5, width: 14, height: 14))
        chevron.image = MdShellStyle.symbol(open ? "chevron.down" : "chevron.right", 10, weight: .semibold)
        chevron.contentTintColor = NSColor(md: 0x747474)
        let label = MdShellStyle.label(group["label"] as? String ?? "", .systemFont(ofSize: 14, weight: .medium),
                                       MdShellStyle.text)
        label.sizeToFit()
        label.frame = NSRect(x: 30, y: 2, width: ceil(label.frame.width), height: 20)
        let count = MdShellStyle.label("\(group["count"] as? Int ?? 0)", .systemFont(ofSize: 14),
                                       MdShellStyle.textMuted)
        count.sizeToFit()
        count.frame = NSRect(x: label.frame.maxX + 6, y: 2, width: ceil(count.frame.width) + 2, height: 20)
        [chevron, label, count].forEach(header.addSubview)
        return header
    }

    private func deviceRow(_ row: [String: Any], width: CGFloat) -> NSView {
        let card = MdCardView()
        card.frame = NSRect(x: 0, y: 0, width: width, height: 56)
        let id = row["id"] as? String ?? ""
        let isSelf = row["self"] as? Bool == true
        card.onClick = { [weak self] in self?.send(isSelf ? "info" : "open", id) }
        if row["canConnect"] as? Bool == true {
            card.onDoubleClick = { [weak self] in self?.send("connect", id) }
        }
        let tile = NSView(frame: NSRect(x: 16, y: 12, width: 32, height: 32))
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 7
        tile.layer?.backgroundColor = MdShellStyle.accent.cgColor
        let glyph = NSImageView(frame: NSRect(x: 5, y: 5, width: 22, height: 22))
        glyph.image = MdShellStyle.symbol(row["symbol"] as? String ?? "desktopcomputer", 16, weight: .semibold,
                                          fallback: "desktopcomputer")
        glyph.contentTintColor = .white
        tile.addSubview(glyph)
        card.addSubview(tile)

        let info = MdIconButton(symbol: "info.circle", size: 16, tint: MdShellStyle.textSecondary,
                                tooltip: row["tooltip"] as? String)
        info.frame = NSRect(x: width - 68, y: 15, width: 26, height: 26)
        info.onClick = { [weak self] in self?.send("info", id) }
        card.addSubview(info)
        if !isSelf {
            let next = MdIconButton(symbol: "chevron.right", size: 11, tint: MdShellStyle.textMuted)
            next.frame = NSRect(x: width - 36, y: 15, width: 26, height: 26)
            next.onClick = { [weak self] in self?.send("open", id) }
            card.addSubview(next)
        }

        let name = MdShellStyle.label(row["name"] as? String ?? "", .systemFont(ofSize: 14, weight: .medium),
                                      MdShellStyle.text)
        var tagWidth: CGFloat = 0
        var tag: NSView?
        if let text = row["tag"] as? String {
            let label = MdShellStyle.label(text, .systemFont(ofSize: 11, weight: .medium), MdShellStyle.accent)
            label.sizeToFit()
            let box = NSView(frame: NSRect(x: 0, y: 19, width: ceil(label.frame.width) + 12, height: 18))
            box.wantsLayer = true
            box.layer?.cornerRadius = 4
            box.layer?.backgroundColor = MdShellStyle.accentSoft.cgColor
            label.frame = NSRect(x: 6, y: (18 - label.frame.height) / 2, width: ceil(label.frame.width) + 1,
                                 height: label.frame.height)
            box.addSubview(label)
            tag = box
            tagWidth = box.frame.width + 8
        }
        let maxName = width - 68 - 12 - 56 - tagWidth
        name.frame = NSRect(x: 56, y: 18, width: min(ceil(name.fittingSize.width), maxName), height: 20)
        card.addSubview(name)
        if let tag = tag {
            tag.frame.origin.x = name.frame.maxX + 8
            card.addSubview(tag)
        }
        return card
    }

    private func emptyView(_ empty: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 150))
        let icon = NSImageView(frame: NSRect(x: (width - 48) / 2, y: 0, width: 48, height: 48))
        icon.image = MdShellStyle.symbol(empty["symbol"] as? String ?? "macbook.and.iphone", 34,
                                         fallback: "desktopcomputer")
        icon.contentTintColor = MdShellStyle.textMuted
        let title = MdShellStyle.label(empty["title"] as? String ?? "", .systemFont(ofSize: 15, weight: .semibold),
                                       MdShellStyle.text)
        title.alignment = .center
        title.frame = NSRect(x: 0, y: 60, width: width, height: 20)
        let hint = NSTextField(wrappingLabelWithString: empty["hint"] as? String ?? "")
        hint.font = .systemFont(ofSize: 12.5)
        hint.textColor = MdShellStyle.textMuted
        hint.alignment = .center
        hint.preferredMaxLayoutWidth = min(width, 360)
        let hintSize = hint.fittingSize
        hint.frame = NSRect(x: (width - hintSize.width) / 2, y: 88, width: hintSize.width, height: hintSize.height)
        [icon, title, hint].forEach(view.addSubview)
        view.frame.size.height = hint.frame.maxY
        return view
    }
}

/// Outlined button (UU disconnect_btn_normal: white, C3C8D0 border; hover
/// F5F8FF with a D6EDFF border). Disabled while [onClick] is nil.
private final class MdOutlineButton: MdHotView {
    private let title: NSTextField

    init(_ text: String, height: CGFloat, minWidth: CGFloat = 0, enabled: Bool) {
        title = MdShellStyle.label(text, .systemFont(ofSize: 13),
                                   enabled ? MdShellStyle.text : MdShellStyle.textMuted)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        title.alignment = .center
        addSubview(title)
        let pad: CGFloat = height < 28 ? 8 : 12
        frame.size = NSSize(width: max(minWidth, ceil(title.fittingSize.width) + 2 * pad), height: height)
        paint()
        onHover = { [weak self] _ in self?.paint() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func paint() {
        let hot = hovering && onClick != nil
        layer?.backgroundColor = (hot ? NSColor(md: 0xF5F8FF) : .white).cgColor
        layer?.borderColor = NSColor(md: hot ? 0xD6EDFF : 0xC3C8D0).cgColor
    }

    override func layout() {
        super.layout()
        let h = ceil(title.fittingSize.height)
        title.frame = NSRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
    }
}

/// 设备详情: 「被控中」 panel, then UU Mac's 600×284 preview card (240
/// preview + 1 + 43 tool row).
private final class MdDevicePage: MdScrollPage {
    override var kind: String { "device" }
    private var sessionsOpen = false
    private var deviceId = ""
    private var heroHover = false
    private var clock: Timer?
    private var elapsed: [(label: NSTextField, since: Date, format: String)] = []

    deinit { clock?.invalidate() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            clock?.invalidate()
            clock = nil
        } else {
            startClock()
        }
    }

    private func startClock() {
        guard clock == nil, window != nil, !elapsed.isEmpty else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }

    private func tick() {
        for item in elapsed {
            item.label.stringValue = Self.elapsedText(item.since, item.format)
        }
    }

    private static func elapsedText(_ since: Date, _ format: String) -> String {
        let total = max(0, Int(Date().timeIntervalSince(since)))
        let time = String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
        return format.replacingOccurrences(of: "{0}", with: time)
    }

    override func build(_ state: [String: Any], width: CGFloat) -> CGFloat {
        let id = state["id"] as? String ?? ""
        if id != deviceId {
            deviceId = id
            sessionsOpen = false
        }
        elapsed = []
        let cardWidth = min(600, width - 80)
        let left = floor((width - cardWidth) / 2)
        var y: CGFloat = 30
        if let sessions = state["sessions"] as? [String: Any] {
            let panel = sessionsPanel(sessions, width: cardWidth)
            panel.frame.origin = NSPoint(x: left, y: y)
            content.addSubview(panel)
            y = panel.frame.maxY + 14
        } else {
            sessionsOpen = false
        }
        let card = previewCard(state, width: cardWidth)
        card.frame.origin = NSPoint(x: left, y: y)
        content.addSubview(card)
        if elapsed.isEmpty {
            clock?.invalidate()
            clock = nil
        } else {
            startClock()
        }
        return card.frame.maxY + 28
    }

    // MARK: 被控中

    private func sessionsPanel(_ sessions: [String: Any], width: CGFloat) -> NSView {
        let blue = MdShellStyle.accent
        let panel = MdFlippedView()
        panel.wantsLayer = true
        panel.layer?.backgroundColor = NSColor.white.cgColor
        panel.layer?.cornerRadius = 8
        panel.layer?.borderWidth = 1
        panel.layer?.borderColor = NSColor(md: 0xD6EDFF).cgColor
        panel.layer?.masksToBounds = true

        let bar = MdHotView(frame: NSRect(x: 0, y: 0, width: width, height: 44))
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor(md: 0xDEF0FF).cgColor
        bar.onClick = { [weak self] in
            guard let self = self else { return }
            self.sessionsOpen.toggle()
            self.rebuild()
        }
        let icon = NSImageView(frame: NSRect(x: 16, y: 13, width: 18, height: 18))
        icon.image = MdShellStyle.symbol("display", 15, weight: .medium)
        icon.contentTintColor = blue
        let title = MdShellStyle.label(sessions["title"] as? String ?? "", .systemFont(ofSize: 16, weight: .bold), blue)
        title.frame = NSRect(x: 44, y: 12, width: ceil(title.fittingSize.width) + 1, height: 20)
        let line = NSView(frame: NSRect(x: title.frame.maxX + 12, y: 15, width: 1, height: 14))
        line.wantsLayer = true
        line.layer?.backgroundColor = blue.withAlphaComponent(0.3).cgColor
        let chevron = NSImageView(frame: NSRect(x: width - 12 - 26, y: 9, width: 26, height: 26))
        chevron.image = MdShellStyle.symbol(sessionsOpen ? "chevron.up" : "chevron.down", 12, weight: .semibold)
        chevron.contentTintColor = blue
        let busyAll = sessions["allBusy"] as? Bool == true
        let all = MdOutlineButton(sessions["all"] as? String ?? "", height: 24, enabled: !busyAll)
        if !busyAll { all.onClick = { [weak self] in self?.send("disconnectAll") } }
        all.frame.origin = NSPoint(x: chevron.frame.minX - 8 - all.frame.width, y: 10)
        let headline = MdShellStyle.label(sessions["headline"] as? String ?? "", .systemFont(ofSize: 14), blue)
        headline.frame = NSRect(x: line.frame.maxX + 12, y: 13, width: max(0, all.frame.minX - 12 - line.frame.maxX - 12),
                                height: 18)
        [icon, title, line, headline, all, chevron].forEach(bar.addSubview)
        panel.addSubview(bar)

        var y: CGFloat = 44
        if sessionsOpen {
            y += 6
            let format = sessions["elapsed"] as? String ?? "{0}"
            for group in sessions["groups"] as? [[String: Any]] ?? [] {
                let label = MdShellStyle.label(group["label"] as? String ?? "", .systemFont(ofSize: 12, weight: .medium),
                                               MdShellStyle.textMuted)
                label.frame = NSRect(x: 16, y: y + 6, width: width - 28, height: 16)
                panel.addSubview(label)
                y += 24
                for row in group["rows"] as? [[String: Any]] ?? [] {
                    let view = sessionRow(row, width: width - 28, format: format)
                    view.frame.origin = NSPoint(x: 16, y: y)
                    panel.addSubview(view)
                    y += 58
                }
            }
            y += 8
        }
        panel.frame = NSRect(x: 0, y: 0, width: width, height: y)
        return panel
    }

    private static func tag(_ text: String, filled: Bool) -> NSView {
        let label = MdShellStyle.label(text, .systemFont(ofSize: 11),
                                       filled ? MdShellStyle.accent : MdShellStyle.textSecondary)
        let size = label.fittingSize
        let box = NSView(frame: NSRect(x: 0, y: 0, width: ceil(size.width) + 8, height: 18))
        box.wantsLayer = true
        box.layer?.cornerRadius = 2
        if filled {
            box.layer?.backgroundColor = MdShellStyle.accentSoft.cgColor
        } else {
            box.layer?.borderWidth = 1
            box.layer?.borderColor = NSColor(md: 0xC9CDD4).cgColor
        }
        label.frame = NSRect(x: 4, y: (18 - ceil(size.height)) / 2, width: ceil(size.width), height: ceil(size.height))
        box.addSubview(label)
        return box
    }

    private func sessionRow(_ row: [String: Any], width: CGFloat, format: String) -> NSView {
        let view = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 58))
        let tile = NSView(frame: NSRect(x: 0, y: 9, width: 40, height: 40))
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 4
        tile.layer?.backgroundColor = MdShellStyle.accent.cgColor
        let glyph = NSImageView(frame: NSRect(x: 8, y: 8, width: 24, height: 24))
        glyph.image = MdShellStyle.symbol(row["symbol"] as? String ?? "pc", 18, weight: .medium, fallback: "desktopcomputer")
        glyph.contentTintColor = .white
        tile.addSubview(glyph)
        view.addSubview(tile)

        let busy = row["busy"] as? Bool == true
        let button = MdOutlineButton(row["disconnect"] as? String ?? "", height: 28, minWidth: 80, enabled: !busy)
        let sessionId = row["id"] as? String ?? ""
        if !busy { button.onClick = { [weak self] in self?.send("disconnect", sessionId) } }
        button.frame.origin = NSPoint(x: width - button.frame.width, y: 15)
        view.addSubview(button)

        let textLeft: CGFloat = 52, textRight = button.frame.minX - 12
        let name = MdShellStyle.label(row["name"] as? String ?? "", .systemFont(ofSize: 15), MdShellStyle.text)
        var nameWidth = min(ceil(name.fittingSize.width) + 1, textRight - textLeft)
        var me: NSView?
        if let text = row["me"] as? String {
            let tag = Self.tag(text, filled: true)
            nameWidth = min(nameWidth, textRight - textLeft - tag.frame.width - 6)
            me = tag
        }
        name.frame = NSRect(x: textLeft, y: 9, width: max(0, nameWidth), height: 19)
        view.addSubview(name)
        if let me = me {
            me.frame.origin = NSPoint(x: name.frame.maxX + 6, y: 10)
            view.addSubview(me)
        }
        let type = Self.tag(row["type"] as? String ?? "", filled: false)
        type.frame.origin = NSPoint(x: textLeft, y: 32)
        view.addSubview(type)
        let since = Date(timeIntervalSince1970: (row["since"] as? Double ?? 0) / 1000)
        let time = MdShellStyle.label(Self.elapsedText(since, format),
                                      .monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                                      MdShellStyle.textSecondary)
        time.frame = NSRect(x: type.frame.maxX + 6, y: 32, width: max(0, textRight - type.frame.maxX - 6), height: 17)
        view.addSubview(time)
        elapsed.append((time, since, format))
        return view
    }

    // MARK: Preview card

    private func previewCard(_ state: [String: Any], width: CGFloat) -> NSView {
        let heroHeight = round(width / 2.5)
        let height = heroHeight + 1 + 43
        // Shadow on the outer view, rounded clipping on the inner one.
        let outer = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        outer.wantsLayer = true
        outer.shadow = {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.04)
            shadow.shadowBlurRadius = 10
            shadow.shadowOffset = NSSize(width: 0, height: -2)
            return shadow
        }()
        let card = MdFlippedView(frame: outer.bounds)
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor.white.cgColor
        card.layer?.cornerRadius = 8
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor(md: 0xEBEBEB).cgColor
        card.layer?.masksToBounds = true
        outer.addSubview(card)

        let hero = heroView(state["hero"] as? [String: Any] ?? [:],
                            size: NSSize(width: width, height: heroHeight))
        card.addSubview(hero)
        let divider = NSView(frame: NSRect(x: 0, y: heroHeight, width: width, height: 1))
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor(md: 0xEBEBEB).cgColor
        card.addSubview(divider)
        let row = toolRow(state, width: width)
        row.frame.origin = NSPoint(x: 0, y: heroHeight + 1)
        card.addSubview(row)
        return outer
    }

    private func toolRow(_ state: [String: Any], width: CGFloat) -> NSView {
        let row = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 43))
        let tools = state["tools"] as? [[String: Any]] ?? []
        let gridWidth: CGFloat = 52
        let toolsWidth = width - gridWidth - 1 - CGFloat(max(0, tools.count - 1))
        let each = tools.isEmpty ? 0 : toolsWidth / CGFloat(tools.count)
        var x: CGFloat = 0
        func separator() {
            let sep = NSView(frame: NSRect(x: round(x), y: 12.5, width: 1, height: 18))
            sep.wantsLayer = true
            sep.layer?.backgroundColor = NSColor(md: 0xF0F0F0).cgColor
            row.addSubview(sep)
            x += 1
        }
        for (index, tool) in tools.enumerated() {
            if index > 0 { separator() }
            let enabled = tool["enabled"] as? Bool == true
            let name = tool["id"] as? String ?? ""
            let item = toolItem(symbol: tool["symbol"] as? String ?? "", label: tool["label"] as? String,
                                enabled: enabled)
            item.frame = NSRect(x: round(x), y: 0, width: round(x + each) - round(x), height: 43)
            if enabled { item.onClick = { [weak self] in self?.send("tool", name) } }
            row.addSubview(item)
            x += each
        }
        x = width - gridWidth - 1
        separator()
        let grid = toolItem(symbol: "square.grid.2x2", label: nil, enabled: true)
        grid.frame = NSRect(x: width - gridWidth, y: 0, width: gridWidth, height: 43)
        grid.toolTip = state["more"] as? String
        let moreMenu = state["moreMenu"] as? [[String: Any]] ?? []
        grid.onClick = { [weak self, weak grid] in
            guard let self = self else { return }
            // 更多工具 as a native menu; the Flutter dialog only for 调整顺序.
            guard let grid = grid, !moreMenu.isEmpty else { self.send("more"); return }
            if let choice = MdNativeMenu.popUp(moreMenu, below: grid, alignLeft: false) {
                self.send("moreMenu", choice)
            }
        }
        row.addSubview(grid)
        return row
    }

    private func toolItem(symbol: String, label text: String?, enabled: Bool) -> MdHotView {
        MdToolItem(symbol: symbol, label: text, enabled: enabled)
    }

    // MARK: Hero

    private func heroView(_ hero: [String: Any], size: NSSize) -> NSView {
        let view = MdHotView(frame: NSRect(origin: .zero, size: size))
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        let online = hero["online"] as? Bool == true
        let connected = hero["connected"] as? Bool == true
        let canWake = hero["canWake"] as? Bool == true
        let key = hero["wallpaper"] as? String
        let wallpaper = shell?.image(key)

        let background: CALayer
        if let wallpaper = wallpaper {
            background = CALayer()
            background.contents = connected ? (shell?.blurredImage(key) ?? wallpaper) : wallpaper
            background.contentsGravity = .resizeAspectFill
        } else {
            background = Self.gradient(hero["platform"] as? String ?? "")
        }
        background.frame = view.bounds
        view.layer?.addSublayer(background)

        func overlay(_ color: NSColor) -> NSView {
            let layerView = NSView(frame: view.bounds)
            layerView.wantsLayer = true
            layerView.layer?.backgroundColor = color.cgColor
            view.addSubview(layerView)
            return layerView
        }
        if !online { _ = overlay(NSColor.white.withAlphaComponent(0.22)) }
        if !canWake && wallpaper == nil {
            let glyph = NSImageView(frame: NSRect(x: (size.width - 72) / 2, y: (size.height - 72) / 2, width: 72, height: 72))
            glyph.image = MdShellStyle.symbol(Self.platformSymbol(hero["platform"] as? String ?? ""), 52)
            glyph.contentTintColor = NSColor.white.withAlphaComponent(0.45)
            view.addSubview(glyph)
        }
        if online && !connected {
            let shade = overlay(NSColor.black.withAlphaComponent(0.10))
            let enter = MdFlippedView()
            let text = MdShellStyle.label(hero["enter"] as? String ?? "", .systemFont(ofSize: 16, weight: .semibold), .white)
            let textSize = text.fittingSize
            text.frame = NSRect(x: 0, y: 0, width: ceil(textSize.width) + 1, height: ceil(textSize.height))
            let arrow = NSImageView(frame: NSRect(x: text.frame.maxX + 8, y: (text.frame.height - 20) / 2, width: 20, height: 20))
            arrow.image = MdShellStyle.symbol("arrow.right", 16, weight: .semibold)
            arrow.contentTintColor = .white
            enter.addSubview(text)
            enter.addSubview(arrow)
            enter.wantsLayer = true
            enter.shadow = {
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.2)
                shadow.shadowBlurRadius = 6
                return shadow
            }()
            let enterWidth = arrow.frame.maxX
            enter.frame = NSRect(x: (size.width - enterWidth) / 2, y: (size.height - text.frame.height) / 2,
                                 width: enterWidth, height: text.frame.height)
            view.addSubview(enter)
            let show = { [weak self] (hot: Bool) in
                self?.heroHover = hot
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.15
                    shade.animator().alphaValue = hot ? 1 : 0
                    enter.animator().alphaValue = hot ? 1 : 0
                    enter.animator().frame.origin.x = (size.width - enterWidth) / 2 + (hot ? 6 : 0)
                }
            }
            shade.alphaValue = heroHover ? 1 : 0
            enter.alphaValue = heroHover ? 1 : 0
            if heroHover { enter.frame.origin.x += 6 }
            view.onHover = show
            view.onClick = { [weak self] in self?.send("enter") }
        }
        if connected {
            _ = overlay(NSColor.black.withAlphaComponent(0.42))
            let box = connectedOverlay(hero)
            box.frame.origin = NSPoint(x: (size.width - box.frame.width) / 2, y: (size.height - box.frame.height) / 2)
            view.addSubview(box)
        }
        if canWake {
            let busy = hero["waking"] as? Bool == true
            let power = MdPowerButton(busy: busy)
            power.frame = NSRect(x: (size.width - 72) / 2, y: (size.height - 72) / 2, width: 72, height: 72)
            power.toolTip = hero["powerTip"] as? String
            if !busy { power.onClick = { [weak self] in self?.send("wake") } }
            view.addSubview(power)
            let error = hero["captionError"] as? Bool == true
            let caption = MdShellStyle.label(hero["caption"] as? String ?? "", .systemFont(ofSize: 12),
                                             error ? NSColor(md: 0xB4232A) : MdShellStyle.textSecondary)
            caption.alignment = .center
            Self.align(caption, in: size, y: 0.78, inset: 32)
            view.addSubview(caption)
        }
        if hero["self"] as? Bool == true {
            let text = MdShellStyle.label(hero["selfText"] as? String ?? "", .systemFont(ofSize: 12), MdShellStyle.textMuted)
            text.alignment = .center
            Self.align(text, in: size, y: 0.62, inset: 16)
            view.addSubview(text)
        }
        return view
    }

    /// Flutter's Align(alignment: Alignment(0, y)) for a one-line label.
    private static func align(_ label: NSTextField, in size: NSSize, y: CGFloat, inset: CGFloat) {
        let height = ceil(label.fittingSize.height)
        label.frame = NSRect(x: inset, y: round((size.height - height) * (1 + y) / 2), width: size.width - 2 * inset,
                             height: height)
    }

    /// UU 4.50 desktop_connected: 80-pt glyph, caption, 124×30 button.
    private func connectedOverlay(_ hero: [String: Any]) -> NSView {
        let white = NSColor.white.withAlphaComponent(0.82)
        let box = MdFlippedView()
        let wifi = NSImageView(frame: NSRect(x: 0, y: 4, width: 80, height: 32))
        wifi.image = MdShellStyle.symbol("wifi", 26, weight: .semibold)
        wifi.contentTintColor = white
        let screen = NSView(frame: NSRect(x: 6, y: 34, width: 68, height: 40))
        screen.wantsLayer = true
        screen.layer?.borderWidth = 3
        screen.layer?.borderColor = white.cgColor
        screen.layer?.cornerRadius = 7
        let caption = MdShellStyle.label(hero["connectedText"] as? String ?? "", .systemFont(ofSize: 13),
                                         NSColor.white.withAlphaComponent(0.78))
        caption.alignment = .center
        let captionSize = caption.fittingSize
        let button = MdFilledButton(hero["showWindow"] as? String ?? "")
        button.onClick = { [weak self] in self?.send("showWindow") }
        let width = max(80, ceil(captionSize.width) + 2, button.frame.width)
        wifi.frame.origin.x = (width - 80) / 2
        screen.frame.origin.x = (width - 68) / 2
        caption.frame = NSRect(x: 0, y: 90, width: width, height: ceil(captionSize.height))
        button.frame.origin = NSPoint(x: (width - button.frame.width) / 2, y: caption.frame.maxY + 22)
        [wifi, screen, caption, button].forEach(box.addSubview)
        box.frame = NSRect(x: 0, y: 0, width: width, height: button.frame.maxY)
        return box
    }

    private static func platformSymbol(_ platform: String) -> String {
        switch platform {
        case "mac": return "laptopcomputer"
        case "mobile": return "iphone"
        case "linux": return "terminal"
        default: return "pc"
        }
    }

    /// No remote screenshot: a gradient near the system's default wallpaper.
    private static func gradient(_ platform: String) -> CAGradientLayer {
        let layer = CAGradientLayer()
        // Layer space is not flipped: y = 1 is the top.
        switch platform {
        case "mac":
            layer.colors = [0x2B5DD9, 0x5F8BF0, 0xF2A65A, 0xF7C98C, 0x3A66D8].map { NSColor(md: $0).cgColor }
            layer.locations = [0, 0.35, 0.62, 0.8, 1]
            layer.startPoint = CGPoint(x: 0, y: 1)
            layer.endPoint = CGPoint(x: 1, y: 0)
        case "mobile":
            layer.colors = [0xCFE0FA, 0xA9C4F0].map { NSColor(md: $0).cgColor }
            layer.startPoint = CGPoint(x: 0.5, y: 1)
            layer.endPoint = CGPoint(x: 0.5, y: 0)
        case "linux":
            layer.colors = [0x12343B, 0x1F6F78, 0x4FB3A9].map { NSColor(md: $0).cgColor }
            layer.startPoint = CGPoint(x: 0, y: 1)
            layer.endPoint = CGPoint(x: 1, y: 0)
        default:
            // Flutter RadialGradient(center (0.35, -0.1), radius 1.1).
            layer.type = .radial
            layer.colors = [0x3D7BFF, 0x1C3FBF, 0x0B1640, 0x070B1E].map { NSColor(md: $0).cgColor }
            layer.locations = [0, 0.35, 0.75, 1]
            layer.startPoint = CGPoint(x: 0.675, y: 0.55)
            // Radius 1.1 × the short side; the preview is always 2.5 : 1.
            layer.endPoint = CGPoint(x: 0.675 + 1.1 / 2.5, y: 0.55 + 1.1)
        }
        return layer
    }
}

/// A tool of the preview card's row: 20-pt icon, 6, label, centred.
private final class MdToolItem: MdHotView {
    private let icon = NSImageView()
    private let label: NSTextField?
    private let enabled: Bool

    init(symbol: String, label text: String?, enabled: Bool) {
        self.enabled = enabled
        label = text.map { MdShellStyle.label($0, .systemFont(ofSize: 14), MdShellStyle.textSecondary) }
        super.init(frame: .zero)
        wantsLayer = true
        icon.image = MdShellStyle.symbol(symbol, 15, fallback: "square")
        addSubview(icon)
        label.map(addSubview)
        paint()
        onHover = { [weak self] _ in self?.paint() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func paint() {
        let hot = enabled && hovering
        let color = !enabled ? MdShellStyle.offlineTile : hot ? MdShellStyle.text : MdShellStyle.textSecondary
        icon.contentTintColor = color
        label?.textColor = color
        layer?.backgroundColor = hot ? NSColor(md: 0xF8F8F8).cgColor : nil
    }

    override func layout() {
        super.layout()
        let iconSize: CGFloat = 20
        let labelWidth = label.map { max(0, min(ceil($0.fittingSize.width) + 1, bounds.width - iconSize - 6 - 8)) } ?? 0
        let total = iconSize + (label == nil ? 0 : 6 + labelWidth)
        let start = round((bounds.width - total) / 2)
        icon.frame = NSRect(x: start, y: (bounds.height - iconSize) / 2, width: iconSize, height: iconSize)
        label?.frame = NSRect(x: start + iconSize + 6, y: (bounds.height - 18) / 2, width: labelWidth, height: 18)
    }
}

/// Blue filled button (UU: 4-pt radius, accent / hover / pressed).
private final class MdFilledButton: MdHotView {
    private let title: NSTextField
    private var pressed = false

    private var enabled = true

    init(_ text: String, height: CGFloat = 30, minWidth: CGFloat = 124, padding: CGFloat = 16,
         font: NSFont = .systemFont(ofSize: 14), radius: CGFloat = 4) {
        title = MdShellStyle.label(text, font, .white)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = radius
        title.alignment = .center
        addSubview(title)
        frame.size = NSSize(width: max(minWidth, ceil(title.fittingSize.width) + 2 * padding), height: height)
        paint()
        onHover = { [weak self] _ in self?.paint() }
    }

    /// Disabled: pill grey with muted text, no clicks.
    func setEnabled(_ on: Bool, action: (() -> Void)?) {
        enabled = on
        onClick = on ? action : nil
        title.textColor = on ? .white : MdShellStyle.textMuted
        window?.invalidateCursorRects(for: self)
        paint()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func paint() {
        let color: UInt32 = !enabled ? 0xE9ECF1 : pressed ? 0x1740B0 : hovering ? 0x275BD6 : 0x3A7BFC
        layer?.backgroundColor = NSColor(md: color).cgColor
    }

    override func mouseDown(with event: NSEvent) { pressed = enabled; paint() }
    override func mouseUp(with event: NSEvent) {
        pressed = false
        paint()
        super.mouseUp(with: event)
    }

    override func layout() {
        super.layout()
        let h = ceil(title.fittingSize.height)
        title.frame = NSRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
    }
}

/// 72-pt round power button; a spinning arc while the wake is in flight.
private final class MdPowerButton: MdHotView {
    init(busy: Bool) {
        super.init(frame: NSRect(x: 0, y: 0, width: 72, height: 72))
        wantsLayer = true
        layer?.cornerRadius = 36
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.92).cgColor
        layer?.borderWidth = 1.5
        layer?.borderColor = NSColor.white.cgColor
        shadow = {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.12)
            shadow.shadowBlurRadius = 18
            shadow.shadowOffset = NSSize(width: 0, height: -6)
            return shadow
        }()
        let icon = NSImageView(frame: NSRect(x: 20, y: 20, width: 32, height: 32))
        icon.image = MdShellStyle.symbol("power", 26, weight: .medium)
        icon.contentTintColor = busy ? MdShellStyle.accent.withAlphaComponent(0.55) : MdShellStyle.accent
        addSubview(icon)
        if busy {
            let arc = CAShapeLayer()
            arc.frame = NSRect(x: 4, y: 4, width: 64, height: 64)
            arc.path = CGPath(ellipseIn: CGRect(x: 1.25, y: 1.25, width: 61.5, height: 61.5), transform: nil)
            arc.fillColor = nil
            arc.strokeColor = MdShellStyle.accent.cgColor
            arc.lineWidth = 2.5
            arc.lineCap = .round
            arc.strokeEnd = 0.3
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -2 * Double.pi
            spin.duration = 1
            spin.repeatCount = .infinity
            arc.add(spin, forKey: "spin")
            layer?.addSublayer(arc)
        }
        onHover = { [weak self] hot in
            self?.shadow?.shadowColor = NSColor.black.withAlphaComponent(hot ? 0.18 : 0.12)
            self?.layer?.backgroundColor = NSColor.white.withAlphaComponent(hot ? 1 : 0.92).cgColor
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// UU's small grey button (E9EBEE, hover DFE1E5, radius 4, 13 pt).
private final class MdGreyButton: MdHotView {
    private let title: NSTextField

    init(_ text: String, height: CGFloat, minWidth: CGFloat = 72) {
        title = MdShellStyle.label(text, .systemFont(ofSize: 13), MdShellStyle.text)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        title.alignment = .center
        addSubview(title)
        frame.size = NSSize(width: max(minWidth, ceil(title.fittingSize.width) + 28), height: height)
        paint()
        onHover = { [weak self] _ in self?.paint() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func paint() {
        layer?.backgroundColor = NSColor(md: hovering ? 0xDFE1E5 : 0xE9EBEE).cgColor
    }

    override func layout() {
        super.layout()
        let h = ceil(title.fittingSize.height)
        title.frame = NSRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
    }
}

/// 收藏设备: grey rows with 连接 and ···, 「添加收藏设备」 above them.
private final class MdFavoritesPage: MdScrollPage {
    override var kind: String { "favorites" }

    override func build(_ state: [String: Any], width: CGFloat) -> CGFloat {
        let left: CGFloat = 40, listWidth = min(1080, width - 80)
        let add = MdGreyButton(state["add"] as? String ?? "", height: 24)
        add.frame.origin = NSPoint(x: left + listWidth - add.frame.width, y: 15)
        add.onClick = { [weak self] in self?.send("add") }
        content.addSubview(add)
        var y = add.frame.maxY + 10
        let rows = state["rows"] as? [[String: Any]] ?? []
        if rows.isEmpty, let empty = state["empty"] as? [String: Any] {
            let view = emptyView(empty, width: listWidth)
            view.frame.origin = NSPoint(x: left, y: y + 80)
            content.addSubview(view)
            return view.frame.maxY + 28
        }
        let menu = state["menu"] as? [[String: Any]] ?? []
        let connect = state["connect"] as? String ?? ""
        for row in rows {
            let view = favoriteRow(row, width: listWidth, connect: connect, menu: menu)
            view.frame.origin = NSPoint(x: left, y: y)
            content.addSubview(view)
            y += 56 + 8
        }
        return y + 20
    }

    private func favoriteRow(_ row: [String: Any], width: CGFloat, connect: String,
                             menu: [[String: Any]]) -> NSView {
        let id = row["id"] as? String ?? ""
        let card = MdCardView()
        card.frame = NSRect(x: 0, y: 0, width: width, height: 56)
        card.layer?.cornerRadius = 6
        card.layer?.borderColor = NSColor(md: 0xEBEDF0).cgColor
        card.restColor = NSColor(md: 0xF7F8FA)
        card.hoverColor = NSColor(md: 0xF2F3F5)
        card.onClick = { [weak self] in self?.send("open", id) }
        card.onDoubleClick = { [weak self] in self?.send("connect", id) }

        let tile = NSView(frame: NSRect(x: 15, y: 12, width: 32, height: 32))
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 6
        tile.layer?.backgroundColor = MdShellStyle.accent.cgColor
        let glyph = NSImageView(frame: NSRect(x: 5, y: 5, width: 22, height: 22))
        glyph.image = MdShellStyle.symbol(row["symbol"] as? String ?? "desktopcomputer", 15, weight: .semibold,
                                          fallback: "desktopcomputer")
        glyph.contentTintColor = .white
        tile.addSubview(glyph)
        card.addSubview(tile)

        let more = MdIconButton(symbol: "ellipsis", size: 14, tint: MdShellStyle.textMuted)
        more.layer?.cornerRadius = 4
        more.frame = NSRect(x: width - 14 - 24, y: 17, width: 24, height: 22)
        more.onClick = { [weak self, weak more] in
            guard let self = self, let more = more,
                  let choice = MdNativeMenu.popUp(menu, below: more, alignLeft: false) else { return }
            self.send("menu", ["peer": id, "choice": choice])
        }
        card.addSubview(more)
        let button = MdGreyButton(connect, height: 22)
        button.frame.origin = NSPoint(x: more.frame.minX - 6 - button.frame.width, y: 17)
        button.onClick = { [weak self] in self?.send("connect", id) }
        card.addSubview(button)

        let name = MdShellStyle.label(row["name"] as? String ?? "", .systemFont(ofSize: 14), MdShellStyle.text)
        name.frame = NSRect(x: 57, y: 18, width: max(0, button.frame.minX - 12 - 57), height: 20)
        card.addSubview(name)
        return card
    }

    private func emptyView(_ empty: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        let icon = NSImageView(frame: NSRect(x: (width - 40) / 2, y: 0, width: 40, height: 40))
        icon.image = MdShellStyle.symbol("bookmark", 28)
        icon.contentTintColor = MdShellStyle.textMuted
        let title = MdShellStyle.label(empty["title"] as? String ?? "", .systemFont(ofSize: 14, weight: .medium),
                                       MdShellStyle.text)
        title.alignment = .center
        title.frame = NSRect(x: 0, y: 52, width: width, height: 19)
        let hint = MdShellStyle.label(empty["hint"] as? String ?? "", .systemFont(ofSize: 12.5), MdShellStyle.textMuted)
        hint.alignment = .center
        hint.frame = NSRect(x: 0, y: 77, width: width, height: 17)
        [icon, title, hint].forEach(view.addSubview)
        return view
    }
}

/// 开始协助: setup cards, 本设备 (ID, verification code) and 远控伙伴设备.
private final class MdAssistPage: MdScrollPage, NSTextFieldDelegate {
    override var kind: String { "assist" }
    private var showCode = true
    /// Kept across rebuilds so typing and focus survive state updates.
    private let partnerField = NSTextField()
    private var connectButton: MdFilledButton?

    override init(frame: NSRect) {
        super.init(frame: frame)
        partnerField.font = .systemFont(ofSize: 13)
        partnerField.bezelStyle = .roundedBezel
        partnerField.focusRingType = .default
        partnerField.delegate = self
        partnerField.target = self
        partnerField.action = #selector(submit)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func rebuild() {
        let editor = partnerField.currentEditor()
        let selection = editor?.selectedRange
        super.rebuild()
        if editor != nil, window?.makeFirstResponder(partnerField) == true, let range = selection {
            partnerField.currentEditor()?.selectedRange = range
        }
    }

    private var partnerId: String { partnerField.stringValue.replacingOccurrences(of: " ", with: "") }

    @objc private func submit() {
        guard !partnerId.isEmpty else { return }
        send("connect", partnerId)
    }

    func controlTextDidChange(_ obj: Notification) { updateConnect() }

    private func updateConnect() {
        let on = !partnerField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
        connectButton?.setEnabled(on) { [weak self] in self?.submit() }
    }

    override func build(_ state: [String: Any], width: CGFloat) -> CGFloat {
        let cardWidth = min(680, width - 80)
        let left = floor((width - cardWidth) / 2)
        var y: CGFloat = 28
        let setup = state["setup"] as? [[String: Any]] ?? []
        for (index, item) in setup.enumerated() {
            let card = setupCard(item, width: cardWidth, index: index)
            card.frame.origin = NSPoint(x: left, y: y)
            content.addSubview(card)
            y = card.frame.maxY + (index == setup.count - 1 ? 18 : 10)
        }
        let device = deviceCard(state["device"] as? [String: Any] ?? [:], width: cardWidth)
        device.frame.origin = NSPoint(x: left, y: y)
        content.addSubview(device)
        y = device.frame.maxY + 18
        let partner = partnerCard(state["partner"] as? [String: Any] ?? [:], width: cardWidth)
        partner.frame.origin = NSPoint(x: left, y: y)
        content.addSubview(partner)
        return partner.frame.maxY + 28
    }

    /// mdCard(): FAFAFA, 1 pt EBEBEB, radius 8.
    private static func card(width: CGFloat, height: CGFloat) -> MdFlippedView {
        let card = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor(md: 0xFAFAFA).cgColor
        card.layer?.cornerRadius = 8
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor(md: 0xEBEBEB).cgColor
        return card
    }

    private static func line(_ card: NSView, y: CGFloat, width: CGFloat) {
        let line = NSView(frame: NSRect(x: 20, y: y, width: width - 40, height: 1))
        line.wantsLayer = true
        line.layer?.backgroundColor = NSColor(md: 0xEBEBEB).cgColor
        card.addSubview(line)
    }

    private static let h2 = NSFont.systemFont(ofSize: 16, weight: .semibold)
    private static let caption = NSFont.systemFont(ofSize: 12)

    private static func big(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithAttributedString: NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 24, weight: .bold),
            .foregroundColor: MdShellStyle.text,
            .kern: 0.5,
        ]))
        field.lineBreakMode = .byClipping
        return field
    }

    private func setupCard(_ item: [String: Any], width: CGFloat, index: Int) -> NSView {
        let card = Self.card(width: width, height: 57)
        let tile = NSView(frame: NSRect(x: 14, y: 14.5, width: 28, height: 28))
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 6
        tile.layer?.backgroundColor = NSColor(md: 0xFEF3C7).cgColor
        let icon = NSImageView(frame: NSRect(x: 5, y: 5, width: 18, height: 18))
        icon.image = MdShellStyle.symbol(item["symbol"] as? String ?? "exclamationmark.triangle.fill", 13,
                                         fallback: "exclamationmark.triangle.fill")
        icon.contentTintColor = NSColor(md: 0xD97706)
        tile.addSubview(icon)
        card.addSubview(tile)
        let button = MdFilledButton(item["action"] as? String ?? "", minWidth: 0, padding: 12,
                                    font: .systemFont(ofSize: 12, weight: .medium), radius: 6)
        button.frame.origin = NSPoint(x: width - 14 - button.frame.width, y: 13.5)
        button.onClick = { [weak self] in self?.send("setup", index) }
        card.addSubview(button)
        let textWidth = button.frame.minX - 12 - 54
        let title = MdShellStyle.label(item["title"] as? String ?? "", .systemFont(ofSize: 14, weight: .medium),
                                       MdShellStyle.text)
        title.frame = NSRect(x: 54, y: 10, width: textWidth, height: 19)
        let body = MdShellStyle.label(item["body"] as? String ?? "", Self.caption, MdShellStyle.textSecondary)
        body.frame = NSRect(x: 54, y: 31, width: textWidth, height: 16)
        card.addSubview(title)
        card.addSubview(body)
        return card
    }

    private func deviceCard(_ device: [String: Any], width: CGFloat) -> NSView {
        let card = Self.card(width: width, height: 162)
        let title = MdShellStyle.label(device["title"] as? String ?? "", Self.h2, MdShellStyle.text)
        title.frame = NSRect(x: 20, y: 17, width: 200, height: 22)
        card.addSubview(title)
        // Header: 允许他人远程协助 + switch, right-aligned.
        let service = device["service"] as? Bool == true
        let toggle: NSControl
        if #available(macOS 10.15, *) {
            let control = NSSwitch()
            control.controlSize = .small
            control.state = service ? .on : .off
            control.sizeToFit()
            toggle = control
        } else {
            let control = NSButton(checkboxWithTitle: "", target: nil, action: nil)
            control.state = service ? .on : .off
            control.sizeToFit()
            toggle = control
        }
        toggle.target = self
        toggle.action = #selector(serviceToggled(_:))
        toggle.frame.origin = NSPoint(x: width - 20 - toggle.frame.width, y: 28 - toggle.frame.height / 2)
        card.addSubview(toggle)
        let allow = MdShellStyle.label(device["allow"] as? String ?? "", Self.caption, MdShellStyle.textSecondary)
        let allowWidth = ceil(allow.fittingSize.width) + 1
        allow.frame = NSRect(x: toggle.frame.minX - 8 - allowWidth, y: 20, width: allowWidth, height: 16)
        card.addSubview(allow)
        Self.line(card, y: 52, width: width)

        let inner = width - 40
        let leftWidth = floor(inner * 0.4)
        let idLabel = MdShellStyle.label(device["idLabel"] as? String ?? "", Self.caption, MdShellStyle.textSecondary)
        idLabel.frame = NSRect(x: 20, y: 68, width: leftWidth - 8, height: 16)
        card.addSubview(idLabel)
        let id = Self.big(device["id"] as? String ?? "")
        id.isSelectable = true
        id.frame = NSRect(x: 20, y: 94, width: leftWidth - 8, height: 30)
        card.addSubview(id)

        let x0 = 20 + leftWidth
        let methodLabel = MdShellStyle.label(device["methodLabel"] as? String ?? "", Self.caption,
                                             MdShellStyle.textSecondary)
        let methodWidth = ceil(methodLabel.fittingSize.width) + 1
        methodLabel.frame = NSRect(x: x0, y: 68, width: methodWidth, height: 16)
        card.addSubview(methodLabel)
        let chip = MdChip(device["method"] as? String ?? "")
        chip.frame.origin = NSPoint(x: methodLabel.frame.maxX, y: 64)
        let methods = device["methods"] as? [[String: Any]] ?? []
        chip.onClick = { [weak self, weak chip] in
            guard let chip = chip, let choice = MdNativeMenu.popUp(methods, below: chip, alignLeft: true) else { return }
            self?.send("method", choice)
        }
        card.addSubview(chip)

        var x = x0
        let rowY: CGFloat = 94
        if device["temp"] as? Bool == true {
            let code = Self.big(showCode ? device["code"] as? String ?? "" : "••••••")
            let codeWidth = min(ceil(code.fittingSize.width) + 2, width - 20 - x0 - 150)
            code.frame = NSRect(x: x, y: rowY, width: max(0, codeWidth), height: 30)
            card.addSubview(code)
            x = code.frame.maxX + 8
            let eye = MdIconButton(symbol: showCode ? "eye" : "eye.slash", size: 14, tint: MdShellStyle.textSecondary,
                                   tooltip: device[showCode ? "hide" : "show"] as? String)
            eye.layer?.cornerRadius = 13.5
            eye.frame = NSRect(x: x, y: rowY + 1.5, width: 27, height: 27)
            eye.onClick = { [weak self] in
                guard let self = self else { return }
                self.showCode.toggle()
                self.rebuild()
            }
            card.addSubview(eye)
            let gear = MdIconButton(symbol: "gearshape", size: 14, tint: MdShellStyle.textSecondary,
                                    tooltip: device["codeSettings"] as? String)
            gear.layer?.cornerRadius = 13.5
            gear.frame = NSRect(x: eye.frame.maxX, y: rowY + 1.5, width: 27, height: 27)
            let codeMenu = device["codeMenu"] as? [[String: Any]] ?? []
            gear.onClick = { [weak self, weak gear] in
                guard let gear = gear, let choice = MdNativeMenu.popUp(codeMenu, below: gear, alignLeft: false) else { return }
                self?.send("codeMenu", choice)
            }
            card.addSubview(gear)
            x = gear.frame.maxX + 6
            let share = MdSmallButton(device["share"] as? String ?? "")
            share.frame.origin = NSPoint(x: x, y: rowY + 2)
            share.onClick = { [weak self] in self?.send("share") }
            card.addSubview(share)
        } else {
            let code = Self.big("••••••")
            code.frame = NSRect(x: x, y: rowY, width: ceil(code.fittingSize.width) + 2, height: 30)
            card.addSubview(code)
            x = code.frame.maxX + 10
            let change = MdSmallButton(device["change"] as? String ?? "")
            change.frame.origin = NSPoint(x: x, y: rowY + 2)
            change.onClick = { [weak self] in self?.send("change") }
            card.addSubview(change)
            let copy = MdSmallButton(device["copyId"] as? String ?? "")
            copy.frame.origin = NSPoint(x: change.frame.maxX + 6, y: rowY + 2)
            copy.onClick = { [weak self] in self?.send("copyId") }
            card.addSubview(copy)
        }
        let caption = MdShellStyle.label(device["caption"] as? String ?? "", Self.caption, MdShellStyle.textSecondary)
        caption.frame = NSRect(x: x0, y: rowY + 34, width: width - 20 - x0, height: 16)
        card.addSubview(caption)
        return card
    }

    @objc private func serviceToggled(_ sender: NSButton) {
        send("service", sender.state == .on)
    }

    private func partnerCard(_ partner: [String: Any], width: CGFloat) -> NSView {
        let card = Self.card(width: width, height: 160)
        let title = MdShellStyle.label(partner["title"] as? String ?? "", Self.h2, MdShellStyle.text)
        title.frame = NSRect(x: 20, y: 17, width: width - 40, height: 22)
        let subtitle = MdShellStyle.label(partner["subtitle"] as? String ?? "", Self.caption, MdShellStyle.textSecondary)
        subtitle.frame = NSRect(x: 20, y: 42, width: width - 40, height: 16)
        Self.line(card, y: 70, width: width)
        let label = MdShellStyle.label(partner["label"] as? String ?? "", Self.caption, MdShellStyle.textSecondary)
        label.frame = NSRect(x: 20, y: 82, width: width - 40, height: 16)
        partnerField.placeholderString = partner["placeholder"] as? String
        partnerField.frame = NSRect(x: 20, y: 106, width: 220, height: 30)
        let button = MdFilledButton(partner["connect"] as? String ?? "", height: 30, minWidth: 96, radius: 6)
        button.frame.origin = NSPoint(x: partnerField.frame.maxX + 12, y: 106)
        connectButton = button
        [title, subtitle, label, partnerField, button].forEach(card.addSubview)
        updateConnect()
        return card
    }
}

/// 验证方式 chip: 12-pt label + chevron, hover tint.
private final class MdChip: MdHotView {
    init(_ text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        let label = MdShellStyle.label(text, .systemFont(ofSize: 12, weight: .medium), MdShellStyle.text)
        let width = ceil(label.fittingSize.width) + 1
        label.frame = NSRect(x: 6, y: 4, width: width, height: 16)
        let chevron = NSImageView(frame: NSRect(x: label.frame.maxX + 1, y: 4, width: 16, height: 16))
        chevron.image = MdShellStyle.symbol("chevron.down", 9, weight: .semibold)
        chevron.contentTintColor = MdShellStyle.textSecondary
        addSubview(label)
        addSubview(chevron)
        frame.size = NSSize(width: chevron.frame.maxX + 4, height: 24)
        onHover = { [weak self] hot in
            self?.layer?.backgroundColor = hot ? NSColor.black.withAlphaComponent(0.05).cgColor : nil
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// Assist page's pill button (E9ECF1, radius 5, 12-pt medium).
private final class MdSmallButton: MdHotView {
    init(_ text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        let label = MdShellStyle.label(text, .systemFont(ofSize: 12, weight: .medium), MdShellStyle.text)
        let size = label.fittingSize
        label.frame = NSRect(x: 10, y: 5, width: ceil(size.width) + 1, height: 16)
        addSubview(label)
        frame.size = NSSize(width: label.frame.maxX + 10, height: 26)
        let paint: (Bool) -> Void = { [weak self] hot in
            self?.layer?.backgroundColor = NSColor(md: hot ? 0xDFE2E8 : 0xE9ECF1).cgColor
        }
        paint(false)
        onHover = paint
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// 我的: profile header, then grouped sections (账号安全, 我的设备).
private final class MdAccountPage: MdScrollPage {
    override var kind: String { "account" }

    override func build(_ state: [String: Any], width: CGFloat) -> CGFloat {
        let cardWidth = min(680, width - 72)
        let left = floor((width - cardWidth) / 2)
        let header = headerCard(state, width: cardWidth)
        header.frame.origin = NSPoint(x: left, y: 24)
        content.addSubview(header)
        var y = header.frame.maxY + 22
        for section in state["sections"] as? [[String: Any]] ?? [] {
            let view = sectionView(section, width: cardWidth)
            view.frame.origin = NSPoint(x: left, y: y)
            content.addSubview(view)
            y = view.frame.maxY + 22
        }
        return y + 6
    }

    private static func card(width: CGFloat, height: CGFloat) -> MdFlippedView {
        let card = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor(md: 0xFAFAFA).cgColor
        card.layer?.cornerRadius = 8
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor(md: 0xEBEBEB).cgColor
        card.layer?.masksToBounds = true
        return card
    }

    private func headerCard(_ state: [String: Any], width: CGFloat) -> NSView {
        let card = Self.card(width: width, height: 88)
        let avatar = MdAvatarView(image: shell?.image(state["avatar"] as? String),
                                  initial: state["initial"] as? String ?? "?",
                                  busy: state["busy"] as? Bool == true,
                                  change: state["avatarChange"] as? String ?? "")
        avatar.frame = NSRect(x: 18, y: 16, width: 56, height: 56)
        avatar.toolTip = state["avatarTip"] as? String
        let menu = state["avatarMenu"] as? [[String: Any]]
        if state["busy"] as? Bool != true {
            avatar.onClick = { [weak self, weak avatar] in
                guard let self = self else { return }
                guard let menu = menu else { return self.send("avatar", 0) }
                guard let avatar = avatar,
                      let choice = MdNativeMenu.popUp(menu, below: avatar, alignLeft: true) else { return }
                self.send("avatar", choice)
            }
        }
        card.addSubview(avatar)

        let signOut = MdSignOutButton(state["signOut"] as? String ?? "")
        signOut.frame.origin = NSPoint(x: width - 16 - signOut.frame.width, y: 29)
        signOut.onClick = { [weak self] in self?.send("signOut") }
        card.addSubview(signOut)

        let textLeft: CGFloat = 88, textWidth = signOut.frame.minX - 12 - 88
        let name = MdNameLine(state["name"] as? String ?? "", maxWidth: textWidth)
        name.frame.origin = NSPoint(x: textLeft, y: 22)
        name.toolTip = state["nameTip"] as? String
        name.onClick = { [weak self] in self?.send("nickname") }
        card.addSubview(name)
        let handle = MdShellStyle.label(state["handle"] as? String ?? "", .systemFont(ofSize: 12),
                                        MdShellStyle.textSecondary)
        handle.isSelectable = true
        let handleWidth = min(ceil(handle.fittingSize.width) + 2, textWidth)
        handle.frame = NSRect(x: textLeft, y: 47, width: handleWidth, height: 16)
        card.addSubview(handle)
        if let retry = state["retry"] as? String {
            let link = MdHotView()
            let label = MdShellStyle.label(retry, .systemFont(ofSize: 12), MdShellStyle.accent)
            label.frame = NSRect(x: 0, y: 0, width: ceil(label.fittingSize.width) + 1, height: 16)
            link.addSubview(label)
            link.frame = NSRect(x: handle.frame.maxX, y: 47, width: label.frame.width, height: 16)
            link.onClick = { [weak self] in self?.send("retry") }
            card.addSubview(link)
        }
        return card
    }

    private func sectionView(_ section: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView()
        let title = MdShellStyle.label(section["title"] as? String ?? "", .systemFont(ofSize: 13, weight: .semibold),
                                       MdShellStyle.textSecondary)
        title.frame = NSRect(x: 4, y: 0, width: width - 8, height: 18)
        view.addSubview(title)
        if let trailing = section["trailing"] as? String {
            let label = MdShellStyle.label(trailing, .systemFont(ofSize: 12), MdShellStyle.textMuted)
            label.alignment = .right
            label.frame = NSRect(x: width - 4 - 160, y: 1, width: 160, height: 16)
            view.addSubview(label)
        }
        let rows = section["rows"] as? [[String: Any]] ?? []
        var y: CGFloat = 0
        let card = Self.card(width: width, height: 0)
        if rows.isEmpty, let empty = section["empty"] as? String {
            let label = MdShellStyle.label(empty, .systemFont(ofSize: 12), MdShellStyle.textSecondary)
            label.frame = NSRect(x: 16, y: 16, width: width - 32, height: 16)
            card.addSubview(label)
            y = 48
        }
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let line = NSView(frame: NSRect(x: 56, y: y, width: width - 56, height: 1))
                line.wantsLayer = true
                line.layer?.backgroundColor = NSColor(md: 0xF0F0F0).cgColor
                card.addSubview(line)
                y += 1
            }
            let rowView = row["id"] != nil ? linkRow(row, width: width) : deviceRow(row, width: width)
            rowView.frame.origin = NSPoint(x: 0, y: y)
            card.addSubview(rowView)
            y += rowView.frame.height
        }
        card.frame = NSRect(x: 0, y: 26, width: width, height: y)
        view.addSubview(card)
        view.frame.size = NSSize(width: width, height: card.frame.maxY)
        return view
    }

    private static func glyph(_ symbol: String, dim: Bool) -> NSView {
        let tile = NSView(frame: NSRect(x: 14, y: 13, width: 28, height: 28))
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 7
        tile.layer?.backgroundColor = (dim ? NSColor(md: 0xF0F1F3) : MdShellStyle.accentSoft).cgColor
        let icon = NSImageView(frame: NSRect(x: 4, y: 4, width: 20, height: 20))
        icon.image = MdShellStyle.symbol(symbol, 13, weight: .medium, fallback: "desktopcomputer")
        icon.contentTintColor = dim ? MdShellStyle.offlineTile : MdShellStyle.accent
        tile.addSubview(icon)
        return tile
    }

    private func linkRow(_ row: [String: Any], width: CGFloat) -> NSView {
        let view = MdHotView(frame: NSRect(x: 0, y: 0, width: width, height: 54))
        view.wantsLayer = true
        view.addSubview(Self.glyph(row["symbol"] as? String ?? "lock", dim: false))
        let arrow = NSImageView(frame: NSRect(x: width - 14 - 14, y: 20, width: 14, height: 14))
        arrow.image = MdShellStyle.symbol("arrow.up.right", 10, weight: .semibold)
        let value = MdShellStyle.label(row["value"] as? String ?? "", .systemFont(ofSize: 12.5), MdShellStyle.textMuted)
        let valueWidth = ceil(value.fittingSize.width) + 1
        value.frame = NSRect(x: arrow.frame.minX - 4 - valueWidth, y: 18, width: valueWidth, height: 17)
        let label = MdShellStyle.label(row["label"] as? String ?? "", .systemFont(ofSize: 14, weight: .medium),
                                       MdShellStyle.text)
        label.frame = NSRect(x: 56, y: 17, width: value.frame.minX - 12 - 56, height: 19)
        [arrow, value, label].forEach(view.addSubview)
        let paint: (Bool) -> Void = { [weak view] hot in
            view?.layer?.backgroundColor = hot ? NSColor(md: 0xF5F5F5).cgColor : nil
            value.textColor = hot ? MdShellStyle.accent : MdShellStyle.textMuted
            arrow.contentTintColor = hot ? MdShellStyle.accent : MdShellStyle.textMuted
        }
        paint(false)
        view.onHover = paint
        let id = row["id"] as? String ?? ""
        view.onClick = { [weak self] in self?.send("row", id) }
        return view
    }

    private func deviceRow(_ row: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 56))
        let online = row["online"] as? Bool == true
        view.addSubview(Self.glyph(row["symbol"] as? String ?? "desktopcomputer", dim: !online))
        // Status chip: 22 high, green when online.
        let status = MdShellStyle.label(row["status"] as? String ?? "", .systemFont(ofSize: 11.5, weight: .medium),
                                        online ? NSColor(md: 0x248A3D) : MdShellStyle.textMuted)
        let statusWidth = ceil(status.fittingSize.width) + 1
        let chip = NSView(frame: NSRect(x: 0, y: 17, width: 8 + 6 + 5 + statusWidth + 8, height: 22))
        chip.frame.origin.x = width - 14 - chip.frame.width
        chip.wantsLayer = true
        chip.layer?.cornerRadius = 11
        chip.layer?.backgroundColor = NSColor(md: online ? 0xE8F8EC : 0xF0F1F3).cgColor
        let dot = NSView(frame: NSRect(x: 8, y: 8, width: 6, height: 6))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.layer?.backgroundColor = (online ? MdShellStyle.online : NSColor(md: 0xD0D2D6)).cgColor
        status.frame = NSRect(x: 19, y: 3, width: statusWidth, height: 16)
        chip.addSubview(dot)
        chip.addSubview(status)
        view.addSubview(chip)

        let textRight = chip.frame.minX - 12
        let name = MdShellStyle.label(row["label"] as? String ?? "", .systemFont(ofSize: 14, weight: .medium),
                                      MdShellStyle.text)
        var tag: NSView?
        var tagWidth: CGFloat = 0
        if let text = row["tag"] as? String {
            let label = MdShellStyle.label(text, .systemFont(ofSize: 10.5), MdShellStyle.accent)
            let size = label.fittingSize
            let box = NSView(frame: NSRect(x: 0, y: 11, width: ceil(size.width) + 10, height: 16))
            box.wantsLayer = true
            box.layer?.cornerRadius = 4
            box.layer?.backgroundColor = MdShellStyle.accentSoft.cgColor
            label.frame = NSRect(x: 5, y: (16 - ceil(size.height)) / 2, width: ceil(size.width) + 1, height: ceil(size.height))
            box.addSubview(label)
            tag = box
            tagWidth = box.frame.width + 6
        }
        name.frame = NSRect(x: 56, y: 9, width: max(0, min(ceil(name.fittingSize.width) + 1, textRight - 56 - tagWidth)),
                            height: 19)
        view.addSubview(name)
        if let tag = tag {
            tag.frame.origin.x = name.frame.maxX + 6
            view.addSubview(tag)
        }
        let detail = MdShellStyle.label(row["detail"] as? String ?? "", .monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                                        MdShellStyle.textMuted)
        detail.frame = NSRect(x: 56, y: 30, width: textRight - 56, height: 16)
        view.addSubview(detail)
        return view
    }
}

/// Round account avatar: the picture, else the initial on the brand
/// gradient; a dark overlay with a camera on hover (spinner while busy).
private final class MdAvatarView: MdHotView {
    private let overlay = NSView()

    init(image: NSImage?, initial: String, busy: Bool, change: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 56, height: 56))
        wantsLayer = true
        layer?.cornerRadius = 28
        layer?.masksToBounds = true
        if let image = image {
            let face = CALayer()
            face.frame = bounds
            face.contents = image
            face.contentsGravity = .resizeAspectFill
            layer?.addSublayer(face)
            layer?.borderWidth = 0.5
            layer?.borderColor = NSColor.black.withAlphaComponent(0.06).cgColor
        } else {
            let gradient = CAGradientLayer()
            gradient.frame = bounds
            gradient.colors = [NSColor(md: 0x5397FF).cgColor, NSColor(md: 0x2678F6).cgColor]
            gradient.startPoint = CGPoint(x: 0, y: 1)
            gradient.endPoint = CGPoint(x: 1, y: 0)
            layer?.addSublayer(gradient)
            let letter = MdShellStyle.label(initial, .systemFont(ofSize: 56 * 0.42, weight: .semibold), .white)
            letter.alignment = .center
            let height = ceil(letter.fittingSize.height)
            letter.frame = NSRect(x: 0, y: (56 - height) / 2, width: 56, height: height)
            addSubview(letter)
        }
        overlay.frame = bounds
        overlay.wantsLayer = true
        overlay.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.42).cgColor
        if busy {
            let spinner = NSProgressIndicator(frame: NSRect(x: 19, y: 19, width: 18, height: 18))
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.appearance = NSAppearance(named: .darkAqua)
            spinner.startAnimation(nil)
            overlay.addSubview(spinner)
        } else {
            let camera = NSImageView(frame: NSRect(x: 19, y: 11, width: 18, height: 18))
            camera.image = MdShellStyle.symbol("camera", 13)
            camera.contentTintColor = .white
            let label = MdShellStyle.label(change, .systemFont(ofSize: 10.5, weight: .medium), .white)
            label.alignment = .center
            label.frame = NSRect(x: 0, y: 30, width: 56, height: 14)
            overlay.addSubview(camera)
            overlay.addSubview(label)
        }
        overlay.alphaValue = busy ? 1 : 0
        addSubview(overlay)
        onHover = { [weak self] hot in
            guard let self = self, !busy else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                self.overlay.animator().alphaValue = hot ? 1 : 0
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// Nickname with a pencil that brightens on hover.
private final class MdNameLine: MdHotView {
    init(_ name: String, maxWidth: CGFloat) {
        super.init(frame: .zero)
        let label = MdShellStyle.label(name, .systemFont(ofSize: 16, weight: .semibold), MdShellStyle.text)
        let width = min(ceil(label.fittingSize.width) + 1, max(0, maxWidth - 20))
        label.frame = NSRect(x: 0, y: 0, width: width, height: 21)
        let pencil = NSImageView(frame: NSRect(x: width + 6, y: 3.5, width: 14, height: 14))
        pencil.image = MdShellStyle.symbol("pencil", 11, weight: .medium)
        addSubview(label)
        addSubview(pencil)
        frame.size = NSSize(width: pencil.frame.maxX, height: 21)
        let paint: (Bool) -> Void = { hot in
            pencil.contentTintColor = hot ? MdShellStyle.accent : MdShellStyle.textMuted
            pencil.alphaValue = hot ? 1 : 0.45
        }
        paint(false)
        onHover = paint
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// 退出登录: white pill that turns red on hover.
private final class MdSignOutButton: MdHotView {
    init(_ text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 15
        layer?.borderWidth = 1
        let label = MdShellStyle.label(text, .systemFont(ofSize: 12.5, weight: .medium), MdShellStyle.textSecondary)
        let size = label.fittingSize
        label.frame = NSRect(x: 14, y: (30 - ceil(size.height)) / 2, width: ceil(size.width) + 1, height: ceil(size.height))
        addSubview(label)
        frame.size = NSSize(width: label.frame.maxX + 14, height: 30)
        let paint: (Bool) -> Void = { [weak self] hot in
            self?.layer?.backgroundColor = (hot ? NSColor(md: 0xFFF1F1) : .white).cgColor
            self?.layer?.borderColor = NSColor(md: hot ? 0xF6C9CA : 0xEBEBEB).cgColor
            label.textColor = hot ? NSColor(md: 0xE63E2A) : MdShellStyle.textSecondary
        }
        paint(false)
        onHover = paint
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

// MARK: - Native forms (settings window, sheets)

/// Renders Flutter's form schema (groups of rows) with native controls and
/// reports clicks through [send] as (id, value). Text fields keep their text
/// across renders; it is replaced only when a field's "rev" moves. Buttons
/// carry what is typed in the fields as {fields: {id: text}}.
final class MdForm: NSObject {
    var send: (String, Any?) -> Void = { _, _ in }
    private var fields: [String: (field: NSTextField, rev: String)] = [:]
    private var actions: [ObjectIdentifier: (id: String, kind: String)] = [:]
    private var hairline: CGFloat = 0.5
    /// Width of the field labels in the group being laid out (the widest).
    private var fieldLabelWidth: CGFloat = 92

    func fieldValues() -> [String: String] {
        fields.mapValues { $0.field.stringValue }
    }

    /// Starts a render: forgets the old controls and returns a closure that
    /// puts the keyboard focus (and selection) back into the same field.
    func begin(in window: NSWindow?) -> () -> Void {
        hairline = 1 / (window?.backingScaleFactor ?? 2)
        let responder = window?.firstResponder as? NSTextView
        let focused = fields.values.first { $0.field.currentEditor() != nil && $0.field.currentEditor() === responder }?.field
        let selection = responder?.selectedRange()
        actions = [:]
        return { [weak window] in
            guard let field = focused, field.window != nil, window?.makeFirstResponder(field) == true,
                  let range = selection else { return }
            field.currentEditor()?.selectedRange = range
        }
    }

    /// Lays [groups] out in [view] from ([x], [y]); returns the bottom of the
    /// last group plus a 10-pt gap. A lock banner goes above the first locked
    /// group when [lock] is set.
    func render(_ groups: [[String: Any]], lock: [String: Any]?, in view: NSView,
                x: CGFloat, y top: CGFloat, width: CGFloat) -> CGFloat {
        var y = top
        var bannerShown = false
        for group in groups {
            let locked = group["locked"] as? Bool == true && lock != nil
            if locked, !bannerShown, let lock = lock {
                let banner = lockBanner(lock, width: width)
                banner.frame.origin = NSPoint(x: x, y: y)
                view.addSubview(banner)
                y = banner.frame.maxY + 14
                bannerShown = true
            }
            let groupView = self.groupView(group, width: width, locked: locked)
            groupView.frame.origin = NSPoint(x: x, y: y)
            view.addSubview(groupView)
            y = groupView.frame.maxY + 10
        }
        return y
    }

    @objc private func controlChanged(_ sender: NSControl) {
        guard let action = actions[ObjectIdentifier(sender)] else { return }
        switch action.kind {
        case "toggle":
            var on = (sender as? NSButton)?.state == .on
            if #available(macOS 10.15, *), let toggle = sender as? NSSwitch { on = toggle.state == .on }
            send(action.id, on)
        case "select":
            send(action.id, (sender as? NSPopUpButton)?.indexOfSelectedItem ?? -1)
        default:
            send(action.id, ["fields": fieldValues()])
        }
    }

    private func lockBanner(_ lock: [String: Any], width: CGFloat) -> NSView {
        let banner = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 46))
        banner.wantsLayer = true
        banner.layer?.cornerRadius = 10
        banner.layer?.backgroundColor = MdShellStyle.accent.withAlphaComponent(0.08).cgColor
        banner.layer?.borderWidth = 1
        banner.layer?.borderColor = MdShellStyle.accent.withAlphaComponent(0.18).cgColor
        let icon = NSImageView(frame: NSRect(x: 14, y: 14, width: 18, height: 18))
        icon.image = MdShellStyle.symbol("lock", 13)
        icon.contentTintColor = MdShellStyle.accent
        let button = NSButton(title: lock["button"] as? String ?? "", target: self, action: #selector(controlChanged(_:)))
        button.bezelStyle = .rounded
        button.bezelColor = MdShellStyle.accent
        button.sizeToFit()
        button.frame.origin = NSPoint(x: width - 10 - button.frame.width, y: (46 - button.frame.height) / 2)
        actions[ObjectIdentifier(button)] = ("_unlock", "button")
        let text = MdShellStyle.label(lock["text"] as? String ?? "", .systemFont(ofSize: 13), MdShellStyle.text)
        text.frame = NSRect(x: 40, y: 14, width: button.frame.minX - 48, height: 18)
        [icon, text, button].forEach(banner.addSubview)
        return banner
    }

    private func groupView(_ group: [String: Any], width: CGFloat, locked: Bool) -> NSView {
        let view = MdFlippedView()
        var y: CGFloat = 0
        if group["header"] != nil || group["action"] != nil {
            if let header = group["header"] as? String {
                let label = MdShellStyle.label(header, .systemFont(ofSize: 13, weight: .semibold), MdShellStyle.text)
                label.frame = NSRect(x: 4, y: 0, width: width - 120, height: 18)
                view.addSubview(label)
            }
            if let action = group["action"] as? [String: Any] {
                let link = MdHotView()
                let label = MdShellStyle.label(action["label"] as? String ?? "", .systemFont(ofSize: 12), MdShellStyle.accent)
                let size = ceil(label.fittingSize.width) + 1
                label.frame = NSRect(x: 0, y: 0, width: size, height: 16)
                link.addSubview(label)
                link.frame = NSRect(x: width - 2 - size, y: 1, width: size, height: 16)
                let id = action["id"] as? String ?? ""
                link.onClick = { [weak self] in self?.send(id, ["fields": self?.fieldValues() ?? [:]]) }
                view.addSubview(link)
            }
            y = 26
        }
        // "plain" groups (guide steps) have no card and no separators.
        let plain = group["plain"] as? Bool == true
        let card: NSView = locked ? MdBlockingView() : MdFlippedView()
        card.wantsLayer = true
        if !plain {
            card.layer?.backgroundColor = NSColor(md: 0xFAFAFA).cgColor
            card.layer?.cornerRadius = 8
            card.layer?.borderWidth = 0.5
            card.layer?.borderColor = NSColor(md: 0xEBEBEB).cgColor
        }
        var rowY: CGFloat = 0
        let rows = group["rows"] as? [[String: Any]] ?? []
        let labelFont = NSFont.systemFont(ofSize: 13, weight: .medium)
        fieldLabelWidth = rows.filter { $0["t"] as? String == "field" }.reduce(92) { width, row in
            let label = row["label"] as? String ?? ""
            return max(width, ceil((label as NSString).size(withAttributes: [.font: labelFont]).width) + 12)
        }
        for (index, row) in rows.enumerated() {
            if index > 0, !plain {
                let line = NSView(frame: NSRect(x: 10, y: rowY, width: width - 20, height: hairline))
                line.wantsLayer = true
                line.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.08).cgColor
                card.addSubview(line)
                rowY += hairline
            }
            let rowView = self.row(row, width: width)
            rowView.frame.origin = NSPoint(x: 0, y: rowY)
            card.addSubview(rowView)
            rowY += rowView.frame.height
        }
        card.frame = NSRect(x: 0, y: y, width: width, height: rowY)
        if locked { card.alphaValue = 0.55 }
        view.addSubview(card)
        y = card.frame.maxY
        if let footer = group["footer"] as? String, !footer.isEmpty {
            let label = NSTextField(wrappingLabelWithString: footer)
            label.font = .systemFont(ofSize: 11.5)
            label.textColor = MdShellStyle.textMuted
            label.preferredMaxLayoutWidth = width - 8
            let height = ceil(label.fittingSize.height)
            label.frame = NSRect(x: 4, y: y + 7, width: width - 8, height: height)
            view.addSubview(label)
            y = label.frame.maxY
        }
        view.frame.size = NSSize(width: width, height: y)
        return view
    }

    // MARK: Rows (UU Mac: 40-pt rows, 13-pt titles 10 from the card edge)

    private func row(_ row: [String: Any], width: CGFloat) -> NSView {
        switch row["t"] as? String {
        case "field": return fieldRow(row, width: width)
        case "info": return infoRow(row, width: width)
        case "step": return stepRow(row, width: width)
        case "capture": return captureRow(row, width: width)
        default: break
        }
        let view = MdFlippedView()
        var trailing: [NSView] = []
        let id = row["id"] as? String ?? ""
        switch row["t"] as? String {
        case "toggle":
            let control: NSControl
            let on: NSControl.StateValue = row["value"] as? Bool == true ? .on : .off
            if #available(macOS 10.15, *) {
                let toggle = NSSwitch()
                toggle.state = on
                control = toggle
            } else {
                let box = NSButton(checkboxWithTitle: "", target: nil, action: nil)
                box.state = on
                control = box
            }
            control.target = self
            control.action = #selector(controlChanged(_:))
            control.isEnabled = row["enabled"] as? Bool ?? true
            control.sizeToFit()
            actions[ObjectIdentifier(control)] = (id, "toggle")
            // Optional icon buttons before the switch (e.g. move up / down).
            trailing = buttons(row["buttons"] as? [[String: Any]] ?? []) + [control]
        case "select":
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.addItems(withTitles: row["options"] as? [String] ?? [])
            popup.selectItem(at: row["index"] as? Int ?? -1)
            popup.target = self
            popup.action = #selector(controlChanged(_:))
            popup.sizeToFit()
            popup.frame.size.width = max(popup.frame.width, 150)
            actions[ObjectIdentifier(popup)] = (id, "select")
            trailing = [popup]
        case "keys":
            let keys = row["keys"] as? [String] ?? []
            if keys.isEmpty {
                let empty = MdShellStyle.label(row["empty"] as? String ?? "", .systemFont(ofSize: 12), MdShellStyle.textMuted)
                empty.sizeToFit()
                trailing.append(empty)
            }
            trailing += keys.map { MdKeycap($0) as NSView }
            trailing += buttons(row["buttons"] as? [[String: Any]] ?? [])
        default:
            trailing = buttons(row["buttons"] as? [[String: Any]] ?? [])
        }
        if let badge = row["badge"] as? String, !badge.isEmpty { trailing.insert(Self.badge(badge), at: 0) }
        let x = place(trailing, in: view, right: width - 10)
        // Optional status icon before the title (wake checks).
        var icon: NSImageView?
        var textX: CGFloat = 10
        if let symbol = row["symbol"] as? String {
            let image = NSImageView(frame: NSRect(x: 12, y: 0, width: 17, height: 17))
            image.image = MdShellStyle.symbol(symbol, 14)
            image.contentTintColor = Self.statusColor(row["symbolColor"] as? String)
            icon = image
            textX = 40
        }
        let textWidth = x - textX - 8
        let muted = row["muted"] as? Bool == true
        let title = NSTextField(wrappingLabelWithString: row["title"] as? String ?? "")
        title.font = .systemFont(ofSize: 13, weight: muted ? .regular : .medium)
        title.textColor = muted ? MdShellStyle.textMuted : MdShellStyle.text
        title.isSelectable = false
        title.preferredMaxLayoutWidth = textWidth
        let titleHeight = ceil(title.fittingSize.height)
        var textHeight = titleHeight
        var desc: NSTextField?
        if let text = row["desc"] as? String, !text.isEmpty {
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = .systemFont(ofSize: 11)
            label.textColor = MdShellStyle.textMuted
            label.isSelectable = false
            label.preferredMaxLayoutWidth = textWidth
            textHeight += 3 + ceil(label.fittingSize.height)
            desc = label
        }
        let height = max(40, textHeight + 16)
        var ty = (height - textHeight) / 2
        title.frame = NSRect(x: textX, y: ty, width: textWidth, height: titleHeight)
        view.addSubview(title)
        if let icon = icon {
            icon.frame.origin.y = ty + round((min(titleHeight, 18) - 17) / 2)
            view.addSubview(icon)
        }
        if let desc = desc {
            ty += titleHeight + 3
            desc.frame = NSRect(x: textX, y: ty, width: textWidth, height: ceil(desc.fittingSize.height))
            view.addSubview(desc)
        }
        center(trailing, height: height)
        view.frame.size = NSSize(width: width, height: height)
        return view
    }

    private static func statusColor(_ name: String?) -> NSColor {
        switch name {
        case "ok": return NSColor(md: 0x2E9F5B)
        case "warn": return NSColor(md: 0xE08A1E)
        case "error": return NSColor(md: 0xE63E2A)
        default: return MdShellStyle.textMuted
        }
    }

    /// A small accent chip (e.g. 可自动修复).
    private static func badge(_ text: String) -> NSView {
        let label = MdShellStyle.label(text, .systemFont(ofSize: 10.5), MdShellStyle.accent)
        let width = ceil(label.fittingSize.width) + 10
        let chip = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 18))
        chip.wantsLayer = true
        chip.layer?.cornerRadius = 4
        chip.layer?.backgroundColor = MdShellStyle.accentSoft.cgColor
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 2, width: width, height: 14)
        chip.addSubview(label)
        return chip
    }

    /// Adds [controls] right to left ending at [right], 8 apart (4 between
    /// keycaps); returns the left edge.
    private func place(_ controls: [NSView], in view: NSView, right: CGFloat) -> CGFloat {
        var x = right
        for control in controls.reversed() {
            x -= control.frame.width
            control.frame.origin.x = x
            view.addSubview(control)
            x -= control is MdKeycap ? 4 : 8
        }
        return x
    }

    private func center(_ controls: [NSView], height: CGFloat) {
        for control in controls { control.frame.origin.y = round((height - control.frame.height) / 2) }
    }

    /// Row buttons: text buttons, or borderless icon buttons ("symbol").
    func buttons(_ specs: [[String: Any]]) -> [NSView] {
        specs.map { spec in
            let button: NSButton
            if let symbol = spec["symbol"] as? String {
                button = NSButton(image: MdShellStyle.symbol(symbol, 12) ?? NSImage(), target: self,
                                  action: #selector(controlChanged(_:)))
                button.isBordered = false
                button.contentTintColor = MdShellStyle.textMuted
                button.toolTip = spec["label"] as? String
                button.frame.size = NSSize(width: 22, height: 22)
            } else {
                button = NSButton(title: spec["label"] as? String ?? "", target: self,
                                  action: #selector(controlChanged(_:)))
                button.bezelStyle = .rounded
                if spec["primary"] as? Bool == true { button.bezelColor = MdShellStyle.accent }
                button.sizeToFit()
            }
            button.isEnabled = spec["enabled"] as? Bool ?? true
            actions[ObjectIdentifier(button)] = (spec["id"] as? String ?? "", "button")
            return button
        }
    }

    /// A numbered guide step: title, description and an optional code block
    /// with a copy button (its id is "copy").
    private func stepRow(_ row: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView()
        let badge = NSView(frame: NSRect(x: 2, y: 9, width: 22, height: 22))
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 11
        badge.layer?.backgroundColor = MdShellStyle.accent.cgColor
        let number = MdShellStyle.label("\(row["n"] as? Int ?? 0)", .systemFont(ofSize: 12, weight: .semibold), .white)
        number.alignment = .center
        number.frame = NSRect(x: 0, y: 3, width: 22, height: 16)
        badge.addSubview(number)
        view.addSubview(badge)
        let textX: CGFloat = 36
        let textWidth = width - textX - 2
        var y: CGFloat = 10
        func text(_ string: String, _ font: NSFont, _ color: NSColor, gap: CGFloat) {
            guard !string.isEmpty else { return }
            let label = NSTextField(wrappingLabelWithString: string)
            label.font = font
            label.textColor = color
            label.isSelectable = false
            label.preferredMaxLayoutWidth = textWidth
            let height = ceil(label.fittingSize.height)
            label.frame = NSRect(x: textX, y: y, width: textWidth, height: height)
            view.addSubview(label)
            y += height + gap
        }
        text(row["title"] as? String ?? "", .systemFont(ofSize: 13.5, weight: .semibold), MdShellStyle.text, gap: 4)
        text(row["desc"] as? String ?? "", .systemFont(ofSize: 12.5), MdShellStyle.textSecondary, gap: 0)
        if let code = row["code"] as? String, !code.isEmpty {
            y += 8
            let box = MdFlippedView()
            box.wantsLayer = true
            box.layer?.backgroundColor = NSColor(md: 0xF4F5F7).cgColor
            box.layer?.cornerRadius = 8
            box.layer?.borderWidth = 0.5
            box.layer?.borderColor = NSColor(md: 0xE5E6EB).cgColor
            let label = NSTextField(wrappingLabelWithString: code)
            if #available(macOS 10.15, *) {
                label.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            } else {
                label.font = .userFixedPitchFont(ofSize: 12)
            }
            label.textColor = MdShellStyle.text
            label.isSelectable = true
            label.preferredMaxLayoutWidth = textWidth - 12 - 40
            let height = ceil(label.fittingSize.height)
            label.frame = NSRect(x: 12, y: 10, width: textWidth - 12 - 40, height: height)
            box.addSubview(label)
            box.frame = NSRect(x: textX, y: y, width: textWidth, height: height + 20)
            if let copy = buttons([["id": row["copy"] as? String ?? "", "symbol": "doc.on.doc",
                                    "label": row["copyLabel"] as? String ?? ""]]).first {
                copy.frame.origin = NSPoint(x: textWidth - 30, y: 6)
                box.addSubview(copy)
            }
            view.addSubview(box)
            y = box.frame.maxY
        }
        view.frame.size = NSSize(width: width, height: y + 12)
        return view
    }

    /// Label / value (selectable) / trailing buttons, e.g. 设备信息.
    private func infoRow(_ row: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView()
        let trailing = buttons(row["buttons"] as? [[String: Any]] ?? [])
        let x = place(trailing, in: view, right: width - 10)
        let label = MdShellStyle.label(row["label"] as? String ?? "", .systemFont(ofSize: 13), MdShellStyle.textMuted)
        let value = NSTextField(wrappingLabelWithString: row["value"] as? String ?? "")
        value.font = .systemFont(ofSize: 13)
        value.textColor = row["color"] as? String == "online" ? MdShellStyle.online : MdShellStyle.text
        let valueWidth = x - 106 - 4
        value.preferredMaxLayoutWidth = valueWidth
        let valueHeight = ceil(value.fittingSize.height)
        let height = max(40, valueHeight + 20)
        label.frame = NSRect(x: 14, y: (height - 18) / 2, width: 88, height: 18)
        value.frame = NSRect(x: 106, y: (height - valueHeight) / 2, width: valueWidth, height: valueHeight)
        view.addSubview(label)
        view.addSubview(value)
        center(trailing, height: height)
        view.frame.size = NSSize(width: width, height: height)
        return view
    }

    /// Shortcut recorder: the pressed keys as big caps in a box ("caps", or
    /// "empty" text), then a status line ("status", "symbol", "symbolColor").
    private func captureRow(_ row: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 110))
        let caps = row["caps"] as? [String] ?? []
        let box = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 72))
        box.wantsLayer = true
        box.layer?.cornerRadius = 10
        box.layer?.backgroundColor = NSColor.white.cgColor
        box.layer?.borderWidth = caps.isEmpty ? 1 : 1.5
        box.layer?.borderColor = (caps.isEmpty ? NSColor(md: 0xE4E6EA) : MdShellStyle.accent).cgColor
        view.addSubview(box)
        if caps.isEmpty {
            let label = MdShellStyle.label(row["empty"] as? String ?? "", .systemFont(ofSize: 14), MdShellStyle.textMuted)
            label.alignment = .center
            label.frame = NSRect(x: 10, y: 26, width: width - 20, height: 20)
            box.addSubview(label)
        } else {
            let views = caps.map { cap -> NSView in
                let cell = NSView()
                cell.wantsLayer = true
                cell.layer?.cornerRadius = 7
                cell.layer?.backgroundColor = MdShellStyle.accentSoft.cgColor
                let label = MdShellStyle.label(cap, .systemFont(ofSize: 16, weight: .semibold), MdShellStyle.accent)
                label.alignment = .center
                let w = max(34, ceil(label.fittingSize.width) + 20)
                label.frame = NSRect(x: 0, y: 7, width: w, height: 20)
                cell.addSubview(label)
                cell.frame.size = NSSize(width: w, height: 34)
                return cell
            }
            let total = views.reduce(CGFloat(0)) { $0 + $1.frame.width } + CGFloat(views.count - 1) * 6
            var x = (width - total) / 2
            for cell in views {
                cell.frame.origin = NSPoint(x: x, y: 19)
                box.addSubview(cell)
                x += cell.frame.width + 6
            }
        }
        var textX: CGFloat = 2
        let color = Self.statusColor(row["symbolColor"] as? String)
        if let symbol = row["symbol"] as? String {
            let image = NSImageView(frame: NSRect(x: 2, y: 84, width: 15, height: 15))
            image.image = MdShellStyle.symbol(symbol, 12)
            image.contentTintColor = color
            view.addSubview(image)
            textX = 22
        }
        let status = MdShellStyle.label(row["status"] as? String ?? "", .systemFont(ofSize: 12), color)
        status.lineBreakMode = .byTruncatingTail
        status.frame = NSRect(x: textX, y: 83, width: width - textX, height: 17)
        view.addSubview(status)
        return view
    }

    private func fieldRow(_ row: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 38))
        // Without a label the field fills the row.
        let text = row["label"] as? String ?? ""
        let fieldX: CGFloat = text.isEmpty ? 10 : 14 + fieldLabelWidth
        if !text.isEmpty {
            let label = MdShellStyle.label(text, .systemFont(ofSize: 13, weight: .medium), MdShellStyle.text)
            label.frame = NSRect(x: 14, y: 10, width: fieldLabelWidth, height: 18)
            view.addSubview(label)
        }
        let id = row["id"] as? String ?? ""
        let rev = row["rev"] as? String ?? ""
        let secure = row["secure"] as? Bool == true
        var entry = fields[id]
        if entry == nil || (entry!.field is NSSecureTextField) != secure {
            let field = secure ? NSSecureTextField() : NSTextField()
            field.bezelStyle = .roundedBezel
            field.font = .systemFont(ofSize: 13)
            field.stringValue = row["value"] as? String ?? ""
            entry = (field, rev)
        } else if entry!.rev != rev {
            entry!.field.stringValue = row["value"] as? String ?? ""
            entry!.rev = rev
        }
        let field = entry!.field
        fields[id] = entry
        field.placeholderString = row["placeholder"] as? String
        field.frame = NSRect(x: fieldX, y: 8, width: width - fieldX - (text.isEmpty ? 10 : 14), height: 22)
        view.addSubview(field)
        return view
    }
}

/// 设置 as a real preferences window: toolbar tabs, grouped cards of native
/// controls. Flutter sends each tab as a form ("settingsShow"/"settingsUpdate")
/// and runs what comes back ("settingsEvent" {id, value}).
final class MdSettingsWindow: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    static private(set) var shared: MdSettingsWindow?
    private weak var channel: FlutterMethodChannel?
    private var state: [String: Any] = [:]
    private let scroll = NSScrollView()
    private let content = MdFlippedView()
    private let form = MdForm()
    private var tab = ""
    private static let width: CGFloat = 640

    /// Only the engine that opened the window drives it while it shows.
    static func owned(by channel: FlutterMethodChannel) -> Bool {
        // Until windowWillClose drops the controller (also while minimized).
        guard let owner = shared?.channel else { return true }
        return owner === channel
    }

    static func show(_ state: [String: Any], channel: FlutterMethodChannel, parent: NSWindow?) {
        let controller = shared ?? MdSettingsWindow()
        shared = controller
        controller.channel = channel
        let first = controller.window?.isVisible != true
        controller.update(state)
        if first, let window = controller.window {
            if let parent = parent {
                let frame = parent.frame
                window.setFrameTopLeftPoint(NSPoint(x: frame.midX - window.frame.width / 2, y: frame.maxY - 60))
            } else {
                window.center()
            }
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 480),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .white
        super.init(window: window)
        window.delegate = self
        form.send = { [weak self] id, value in self?.send(id, value) }
        let toolbar = NSToolbar(identifier: "MdSettingsToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        if #available(macOS 11.0, *) { window.toolbarStyle = .preference }
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = content
        window.contentView = scroll
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private var tabs: [[String: Any]] { state["tabs"] as? [[String: Any]] ?? [] }

    func update(_ state: [String: Any]) {
        let oldTabs = tabs.map { $0["id"] as? String ?? "" }
        self.state = state
        let newTabs = tabs.map { $0["id"] as? String ?? "" }
        if let toolbar = window?.toolbar, oldTabs != newTabs {
            while !toolbar.items.isEmpty { toolbar.removeItem(at: 0) }
            for (index, id) in newTabs.enumerated() {
                toolbar.insertItem(withItemIdentifier: NSToolbarItem.Identifier(id), at: index)
            }
        }
        let current = state["tab"] as? String ?? ""
        let switched = current != tab
        tab = current
        window?.toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(current)
        window?.title = tabs.first { $0["id"] as? String == current }?["label"] as? String
            ?? state["title"] as? String ?? ""
        rebuild(resize: switched)
    }

    // MARK: Toolbar

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        tabs.map { NSToolbarItem.Identifier($0["id"] as? String ?? "") }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let tab = tabs.first(where: { $0["id"] as? String == id.rawValue }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = tab["label"] as? String ?? ""
        item.image = MdShellStyle.symbol(tab["symbol"] as? String ?? "gearshape", 17)
        item.target = self
        item.action = #selector(tabClicked(_:))
        return item
    }

    @objc private func tabClicked(_ sender: NSToolbarItem) {
        send("_tab", sender.itemIdentifier.rawValue)
    }

    func windowWillClose(_ notification: Notification) {
        send("_closed")
        MdSettingsWindow.shared = nil
    }

    private func send(_ id: String, _ value: Any? = nil) {
        var args: [String: Any] = ["id": id]
        if let value = value { args["value"] = value }
        channel?.invokeMethod("settingsEvent", arguments: args)
    }

    private func rebuild(resize: Bool) {
        let restore = form.begin(in: window)
        content.subviews.forEach { $0.removeFromSuperview() }
        let width = Self.width
        let bottom = form.render(state["groups"] as? [[String: Any]] ?? [], lock: state["lock"] as? [String: Any],
                                 in: content, x: 20, y: 16, width: width - 40)
        let height = bottom + 10
        content.frame = NSRect(x: 0, y: 0, width: width, height: height)
        restore()
        guard let window = window else { return }
        if resize || !window.isVisible {
            let visible = window.screen?.visibleFrame.height ?? 800
            let target = min(height, min(580, visible - 120))
            var frame = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width, height: max(target, 160)))
            frame.origin.x = window.frame.minX
            frame.origin.y = window.frame.maxY - frame.height
            window.setFrame(frame, display: true, animate: window.isVisible)
            content.scroll(.zero)
        }
    }
}

/// A form as a sheet on the main window ("sheetShow"/"sheetUpdate"/
/// "sheetClose"): title, optional message, groups, an error line and a row
/// of buttons (the "primary" one answers Return, the "cancel" one Esc;
/// "leading" ones sit on the left). Clicks come back as "sheetEvent"
/// {sheet, id, value}; Flutter decides when it closes. A sheet replaced by
/// another, or whose window goes away, reports "_closed".
final class MdFormSheet: NSObject {
    /// Open sheets by token: at most one per parent window, any number of
    /// windows (each window's engine has its own channel and tokens).
    static private var sheets: [String: MdFormSheet] = [:]
    private weak var channel: FlutterMethodChannel?
    private weak var parent: NSWindow?
    private let panel: NSWindow
    private let content = MdFlippedView()
    private let form = MdForm()
    private let scroll = NSScrollView()
    private var state: [String: Any] = [:]
    private var token = ""          // registry key
    private var dartToken: Any = ""  // what Flutter sent

    static func show(_ state: [String: Any], channel: FlutterMethodChannel, parent: NSWindow?) -> Bool {
        // "parent": "settings" puts the sheet on the native settings window.
        var parent = parent
        if state["parent"] as? String == "settings" {
            guard let window = MdSettingsWindow.shared?.window, window.isVisible else { return false }
            parent = window
        }
        guard let parent = parent else { return false }
        // A newer sheet on the same window replaces the old one.
        for old in sheets.values where old.parent === parent { old.close(notify: true) }
        let sheet = MdFormSheet(channel: channel, parent: parent)
        sheet.token = key(channel, state["sheet"])
        sheet.dartToken = state["sheet"] ?? ""
        sheets[sheet.token] = sheet
        sheet.update(state)
        parent.beginSheet(sheet.panel) { [weak sheet] _ in
            guard let sheet = sheet, MdFormSheet.sheets[sheet.token] === sheet else { return }
            // Ended from outside (e.g. the window closed).
            MdFormSheet.sheets[sheet.token] = nil
            sheet.setCapture(false)
            sheet.send("_closed")
        }
        return true
    }

    /// Updates the sheet the state's token names (ignored once it closed).
    static func update(_ state: [String: Any], channel: FlutterMethodChannel) {
        guard let sheet = sheets[key(channel, state["sheet"])] else { return }
        sheet.update(state)
    }

    static func close(_ token: Any?, channel: FlutterMethodChannel) {
        guard let sheet = sheets[key(channel, token)] else { return }
        sheet.close(notify: false)
    }

    /// Registry key: the engine's channel plus its token.
    private static func key(_ channel: FlutterMethodChannel, _ token: Any?) -> String {
        "\(ObjectIdentifier(channel).hashValue):\(token ?? "")"
    }

    private init(channel: FlutterMethodChannel, parent: NSWindow) {
        self.channel = channel
        self.parent = parent
        panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 200), styleMask: [.titled],
                         backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .white
        super.init()
        panel.contentView = content
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        form.send = { [weak self] id, value in self?.send(id, value) }
    }

    /// With "capture": true every key press goes to Flutter as a "key" event
    /// ({keyCode, chars, mods}) instead of the controls; Esc still cancels.
    private var monitor: Any?

    private func setCapture(_ on: Bool) {
        if on, monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
                guard let self = self, event.window === self.panel else { return event }
                if event.type == .keyDown && event.keyCode == 53 { return event } // Esc
                if event.type == .keyDown && event.isARepeat { return nil }
                let flags = event.modifierFlags
                var mods: [String] = []
                if flags.contains(.command) { mods.append("cmd") }
                if flags.contains(.control) { mods.append("ctrl") }
                if flags.contains(.option) { mods.append("alt") }
                if flags.contains(.shift) { mods.append("shift") }
                var value: [String: Any] = ["mods": mods]
                if event.type == .keyDown {
                    value["keyCode"] = Int(event.keyCode)
                    value["chars"] = event.charactersIgnoringModifiers ?? ""
                }
                self.send("key", value)
                return nil
            }
        } else if !on, let m = monitor {
            NSEvent.removeMonitor(m)
            monitor = nil
        }
    }

    private func close(notify: Bool) {
        setCapture(false)
        if MdFormSheet.sheets[token] === self { MdFormSheet.sheets[token] = nil }
        if notify { send("_closed") }
        // An alert on top of the form goes first (it replies -1).
        if let child = panel.attachedSheet { panel.endSheet(child, returnCode: .abort) }
        if panel.sheetParent != nil { parent?.endSheet(panel) }
    }

    private func send(_ id: String, _ value: Any? = nil) {
        var args: [String: Any] = ["sheet": dartToken, "id": id]
        if let value = value { args["value"] = value }
        channel?.invokeMethod("sheetEvent", arguments: args)
    }

    func update(_ state: [String: Any]) {
        self.state = state
        setCapture(state["capture"] as? Bool == true)
        let restore = form.begin(in: panel)
        content.subviews.forEach { $0.removeFromSuperview() }
        let width = CGFloat((state["width"] as? NSNumber)?.doubleValue ?? 420)
        let inner = width - 40
        var y: CGFloat = 20
        if let title = state["title"] as? String, !title.isEmpty {
            let label = MdShellStyle.label(title, .systemFont(ofSize: 15, weight: .semibold), MdShellStyle.text)
            let titleWidth = min(ceil(label.fittingSize.width) + 2, inner - 24)
            label.frame = NSRect(x: 20, y: y, width: titleWidth, height: 20)
            content.addSubview(label)
            if state["busy"] as? Bool == true {
                let spinner = NSProgressIndicator(frame: NSRect(x: 20 + titleWidth + 8, y: y + 2, width: 16, height: 16))
                spinner.style = .spinning
                spinner.controlSize = .small
                spinner.startAnimation(nil)
                content.addSubview(spinner)
            }
            y += 32
        }
        if let message = state["message"] as? String, !message.isEmpty {
            let label = NSTextField(wrappingLabelWithString: message)
            label.font = .systemFont(ofSize: 12)
            label.textColor = MdShellStyle.textSecondary
            label.preferredMaxLayoutWidth = inner
            let height = ceil(label.fittingSize.height)
            label.frame = NSRect(x: 20, y: y, width: inner, height: height)
            content.addSubview(label)
            y += height + 12
        }
        // The groups scroll when taller than "maxHeight" (keeping the position).
        let body = MdFlippedView()
        let bodyHeight = max(0, form.render(state["groups"] as? [[String: Any]] ?? [], lock: nil, in: body,
                                            x: 0, y: 0, width: inner) - 10)
        body.frame = NSRect(x: 0, y: 0, width: inner, height: bodyHeight)
        let maxBody = CGFloat((state["maxHeight"] as? NSNumber)?.doubleValue ?? 480)
        if bodyHeight > maxBody {
            let offset = scroll.documentView == nil ? .zero : scroll.contentView.bounds.origin
            scroll.frame = NSRect(x: 20, y: y, width: inner, height: maxBody)
            scroll.documentView = body
            body.scroll(offset)
            content.addSubview(scroll)
            y += maxBody
        } else {
            body.frame.origin = NSPoint(x: 20, y: y)
            content.addSubview(body)
            y += bodyHeight
        }
        if let error = state["error"] as? String, !error.isEmpty {
            let label = NSTextField(wrappingLabelWithString: error)
            label.font = .systemFont(ofSize: 12)
            label.textColor = .systemRed
            label.preferredMaxLayoutWidth = inner
            let height = ceil(label.fittingSize.height)
            label.frame = NSRect(x: 22, y: y + 8, width: inner - 2, height: height)
            content.addSubview(label)
            y = label.frame.maxY
        }
        y += 20
        let specs = state["buttons"] as? [[String: Any]] ?? []
        let buttons = form.buttons(specs)
        var right = width - 20, left: CGFloat = 20, rowHeight: CGFloat = 0
        for (spec, button) in zip(specs, buttons).reversed() where spec["leading"] as? Bool != true {
            guard let button = button as? NSButton else { continue }
            if spec["cancel"] as? Bool == true { button.keyEquivalent = "\u{1b}" }
            if spec["primary"] as? Bool == true {
                // While capturing, Return is a key to record, not "save".
                let capturing = state["capture"] as? Bool == true
                button.keyEquivalent = capturing ? "" : "\r"
                button.bezelColor = capturing ? .controlAccentColor : nil
            }
            button.frame.size.width = max(button.frame.width, 80)
            right -= button.frame.width
            button.frame.origin = NSPoint(x: right, y: y)
            right -= 10
            rowHeight = max(rowHeight, button.frame.height)
            content.addSubview(button)
        }
        for (spec, button) in zip(specs, buttons) where spec["leading"] as? Bool == true {
            button.frame.origin = NSPoint(x: left, y: y)
            left += button.frame.width + 10
            rowHeight = max(rowHeight, button.frame.height)
            content.addSubview(button)
        }
        y += rowHeight + 18
        restore()
        var frame = panel.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width, height: y))
        frame.origin.x = panel.frame.minX - (frame.width - panel.frame.width) / 2
        frame.origin.y = panel.frame.maxY - frame.height
        panel.setFrame(frame, display: true, animate: panel.isVisible)
        content.frame = NSRect(x: 0, y: 0, width: width, height: y)
        if !panel.isVisible || panel.firstResponder === panel,
           let first = content.firstTextField() {
            panel.makeFirstResponder(first)
        }
    }
}

private extension NSView {
    func firstTextField() -> NSTextField? {
        for view in subviews {
            if let field = view as? NSTextField, field.isEditable { return field }
            if let field = view.firstTextField() { return field }
        }
        return nil
    }
}

/// A view that keeps clicks from the (locked, dimmed) controls inside it.
private final class MdBlockingView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }
}

/// A shortcut key cap (accent soft, 12-pt semibold, 22 high).
private final class MdKeycap: NSView {
    init(_ cap: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.backgroundColor = MdShellStyle.accentSoft.cgColor
        let label = MdShellStyle.label(cap, .systemFont(ofSize: 12, weight: .semibold), MdShellStyle.accent)
        label.alignment = .center
        let width = max(24, ceil(label.fittingSize.width) + 12)
        label.frame = NSRect(x: 0, y: 3, width: width, height: 16)
        addSubview(label)
        frame.size = NSSize(width: width, height: 22)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}
// MYDESK_NATIVE_END
// MYDESK_UI: traffic lights centred in the custom title bars.
enum MdTrafficLights {
    static let observers: [NSObjectProtocol] = [
        NSWindow.didBecomeKeyNotification,
        NSWindow.didBecomeMainNotification,
        NSWindow.didResizeNotification,
        NSWindow.didExitFullScreenNotification,
    ].map { name in
        NotificationCenter.default.addObserver(
            forName: name, object: nil, queue: .main
        ) { notification in
            if let window = notification.object as? NSWindow {
                MdTrafficLights.layout(window)
            }
        }
    }

    static func layout(_ window: NSWindow) {
        guard window.styleMask.contains(.fullSizeContentView),
              !window.styleMask.contains(.fullScreen),
              let close = window.standardWindowButton(.closeButton),
              let mini = window.standardWindowButton(.miniaturizeButton),
              let zoom = window.standardWindowButton(.zoomButton),
              let container = close.superview?.superview else {
            return
        }
        let main = window is MainFlutterWindow
        let bar: CGFloat = main ? 52 : 40
        let spacing: CGFloat = main ? 23 : 20
        let top = ((bar - close.frame.height) / 2).rounded()
        var frame = container.frame
        frame.size.height = close.frame.height + top
        frame.origin.y = window.frame.height - frame.size.height
        container.frame = frame
        for (i, button) in [close, mini, zoom].enumerated() {
            button.setFrameOrigin(NSPoint(x: 18 + CGFloat(i) * spacing, y: 0))
        }
    }
}

class MainFlutterWindow: NSWindow {
    private static let fullscreenWorkAreaSizes = NSMapTable<NSWindow, NSValue>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )
    private static let fullscreenObserver = NotificationCenter.default.addObserver(
        forName: NSWindow.willEnterFullScreenNotification,
        object: nil,
        queue: .main
    ) { notification in
        guard let window = notification.object as? NSWindow,
              let screen = window.screen else {
            return
        }
        fullscreenWorkAreaSizes.setObject(
            NSValue(size: screen.visibleFrame.size),
            forKey: window
        )
    }

    override func awakeFromNib() {
        rustdesk_core_main();
        _ = MainFlutterWindow.fullscreenObserver
        _ = MdTrafficLights.observers // MYDESK_UI
        let flutterViewController = FlutterViewController.init()
        let windowFrame = self.frame
        self.contentViewController = MdShellController.wrap(flutterViewController) // MYDESK_UI
        self.setFrame(windowFrame, display: true)
        // register self method handler
        let registrar = flutterViewController.registrar(forPlugin: "RustDeskPlugin")
        setMethodHandler(registrar: registrar)

        RegisterGeneratedPlugins(registry: flutterViewController)

        FlutterMultiWindowPlugin.setOnWindowCreatedCallback { controller in
            // Register the plugin which you want access from other isolate.
            // DesktopLifecyclePlugin.register(with: controller.registrar(forPlugin: "DesktopLifecyclePlugin"))
            // Note: copy below from above RegisterGeneratedPlugins
            self.setMethodHandler(registrar: controller.registrar(forPlugin: "RustDeskPlugin"))
            DesktopDropPlugin.register(with: controller.registrar(forPlugin: "DesktopDropPlugin"))
            DeviceInfoPlusMacosPlugin.register(with: controller.registrar(forPlugin: "DeviceInfoPlusMacosPlugin"))
            FlutterCustomCursorPlugin.register(with: controller.registrar(forPlugin: "FlutterCustomCursorPlugin"))
            FPPPackageInfoPlusPlugin.register(with: controller.registrar(forPlugin: "FPPPackageInfoPlusPlugin"))
            PathProviderPlugin.register(with: controller.registrar(forPlugin: "PathProviderPlugin"))
            SqflitePlugin.register(with: controller.registrar(forPlugin: "SqflitePlugin"))
            // TrayManagerPlugin.register(with: controller.registrar(forPlugin: "TrayManagerPlugin"))
            UniLinksDesktopPlugin.register(with: controller.registrar(forPlugin: "UniLinksDesktopPlugin"))
            UrlLauncherPlugin.register(with: controller.registrar(forPlugin: "UrlLauncherPlugin"))
            WakelockPlusMacosPlugin.register(with: controller.registrar(forPlugin: "WakelockPlusMacosPlugin"))
            WindowSizePlugin.register(with: controller.registrar(forPlugin: "WindowSizePlugin"))
            TextureRgbaRendererPlugin.register(with: controller.registrar(forPlugin: "TextureRgbaRendererPlugin"))
        }

        super.awakeFromNib()
    }

    override public func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        super.order(place, relativeTo: otherWin)
        hiddenWindowAtLaunch()
    }

    /// Override window theme.
    public func setWindowInterfaceMode(window: NSWindow, themeName: String) {
        window.appearance = NSAppearance(named: themeName == "light" ? .aqua : .darkAqua)
    }

    private func enableNativeRelativeMouseMode(channel: FlutterMethodChannel) -> Bool {
        assert(Thread.isMainThread, "enableNativeRelativeMouseMode must be called on the main thread")
        let state = RelativeMouseState.shared
        if state.enabled {
            // Already enabled: update the channel so this caller receives deltas.
            state.deltaChannel = channel
            return true
        }

        // Dissociate mouse from cursor position - this locks the cursor in place
        // Do this FIRST before setting any state
        let result = CGAssociateMouseAndMouseCursorPosition(0)
        if result != CGError.success {
            NSLog("[RustDesk] Failed to dissociate mouse from cursor position: %d", result.rawValue)
            return false
        }

        // Only set state after CG call succeeds
        state.deltaChannel = channel
        state.accumulatedDeltaX = 0
        state.accumulatedDeltaY = 0

        // Add local event monitor to capture mouse delta.
        // Note: Local event monitors are always called on the main thread,
        // so accessing main-thread-only state is safe here.
        state.eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]) { [weak state] event in
            guard let state = state else { return event }
            // Guard against race: mode may be disabled between weak capture and this check.
            guard state.enabled else { return event }
            let deltaX = event.deltaX
            let deltaY = event.deltaY

            if deltaX != 0 || deltaY != 0 {
                // Accumulate delta (main thread only - NSEvent local monitors always run on main thread)
                state.accumulatedDeltaX += deltaX
                state.accumulatedDeltaY += deltaY

                // Only send if we have integer movement
                let intX = Int(state.accumulatedDeltaX)
                let intY = Int(state.accumulatedDeltaY)

                if intX != 0 || intY != 0 {
                    state.accumulatedDeltaX -= CGFloat(intX)
                    state.accumulatedDeltaY -= CGFloat(intY)

                    // Send delta to Flutter (already on main thread)
                    state.deltaChannel?.invokeMethod("onMouseDelta", arguments: ["dx": intX, "dy": intY])
                }
            }

            return event
        }

        // Check if monitor was created successfully
        if state.eventMonitor == nil {
            NSLog("[RustDesk] Failed to create event monitor for relative mouse mode")
            // Re-associate mouse since we failed
            CGAssociateMouseAndMouseCursorPosition(1)
            state.deltaChannel = nil
            return false
        }

        // Set enabled LAST after everything succeeds
        state.enabled = true
        return true
    }

    private func disableNativeRelativeMouseMode() {
        assert(Thread.isMainThread, "disableNativeRelativeMouseMode must be called on the main thread")
        let state = RelativeMouseState.shared
        if !state.enabled { return }

        state.enabled = false

        // Remove event monitor
        if let monitor = state.eventMonitor {
            NSEvent.removeMonitor(monitor)
            state.eventMonitor = nil
        }

        state.deltaChannel = nil
        state.accumulatedDeltaX = 0
        state.accumulatedDeltaY = 0

        // Re-associate mouse with cursor position (non-blocking with async retry)
        let result = CGAssociateMouseAndMouseCursorPosition(1)
        if result != CGError.success {
            NSLog("[RustDesk] Failed to re-associate mouse with cursor position: %d, scheduling retry...", result.rawValue)
            // Non-blocking retry after 50ms
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                let retryResult = CGAssociateMouseAndMouseCursorPosition(1)
                if retryResult != CGError.success {
                    NSLog("[RustDesk] Retry failed to re-associate mouse: %d. Cursor may remain locked.", retryResult.rawValue)
                }
            }
        }
    }

    public func setMethodHandler(registrar: FlutterPluginRegistrar) {
        MdNative.register(registrar) // MYDESK_UI
        let channel = FlutterMethodChannel(name: "org.rustdesk.rustdesk/host", binaryMessenger: registrar.messenger)
        channel.setMethodCallHandler({
            (call, result) -> Void in
                switch call.method {
                case "setWindowTheme":
                    let arg = call.arguments as! [String: Any]
                    let themeName = arg["themeName"] as? String
                    guard let window = registrar.view?.window else {
                        result(nil)
                        return
                    }
                    self.setWindowInterfaceMode(window: window,themeName: themeName ?? "light")
                    result(nil)
                    break;
                case "terminate":
                    NSApplication.shared.terminate(self)
                    result(nil)
                case "canRecordAudio":
                    switch AVCaptureDevice.authorizationStatus(for: .audio) {
                    case .authorized:
                        result(1)
                        break
                    case .notDetermined:
                        result(0)
                        break
                    default:
                        result(-1)
                        break
                    }
                case "requestRecordAudio":
                    AVCaptureDevice.requestAccess(for: .audio, completionHandler: { granted in
                        DispatchQueue.main.async {
                            result(granted)
                        }
                    })
                    break
                case "bumpMouse":
                    var dx = 0
                    var dy = 0

                    if let argMap = call.arguments as? [String: Any] {
                        dx = (argMap["dx"] as? Int) ?? 0
                        dy = (argMap["dy"] as? Int) ?? 0
                    }
                    else if let argList = call.arguments as? [Any] {
                        dx = argList.count >= 1 ? (argList[0] as? Int) ?? 0 : 0
                        dy = argList.count >= 2 ? (argList[1] as? Int) ?? 0 : 0
                    }

                    var mouseLoc: CGPoint

                    if let dummyEvent = CGEvent(source: nil) { // can this ever fail?
                        mouseLoc = dummyEvent.location
                    }
                    else if let screenFrame = NSScreen.screens.first?.frame {
                        // NeXTStep: Origin is lower-left of primary screen, positive is up
                        // Cocoa Core Graphics: Origin is upper-left of primary screen, positive is down
                        let nsMouseLoc = NSEvent.mouseLocation

                        mouseLoc = CGPoint(
                            x: nsMouseLoc.x,
                            y: NSHeight(screenFrame) - nsMouseLoc.y)
                    }
                    else {
                        result(false)
                        break
                    }

                    let newLoc = CGPoint(x: mouseLoc.x + CGFloat(dx), y: mouseLoc.y + CGFloat(dy))

                    CGDisplayMoveCursorToPoint(0, newLoc)

                    // By default, Cocoa suppresses mouse events briefly after a call to warp the
                    // cursor to a new location. This is good if you want to draw the user's
                    // attention to the fact that the mouse is now in a particular location, but
                    // it's bad in this case; we get called as part of the handling of edge
                    // scrolling, which means the mouse is typically still in motion, and we want
                    // the cursor to keep moving smoothly uninterrupted.
                    //
                    // This function's main action is to toggle whether the mouse cursor is
                    // associated with the mouse position, but setting it to true when it's
                    // already true has the side-effect of cancelling this motion suppression.
                    //
                    // However, we must NOT call this when relative mouse mode is active,
                    // as it would break the pointer lock established by enableNativeRelativeMouseMode.
                    if !RelativeMouseState.shared.enabled {
                        CGAssociateMouseAndMouseCursorPosition(1 /* true */)
                    }

                    result(true)

                case "enableNativeRelativeMouseMode":
                    let success = self.enableNativeRelativeMouseMode(channel: channel)
                    result(success)

                case "disableNativeRelativeMouseMode":
                    self.disableNativeRelativeMouseMode()
                    result(true)

                case "getMacOSWorkAreaSize":
                    guard Thread.isMainThread,
                          let window = registrar.view?.window,
                          let size = MainFlutterWindow.fullscreenWorkAreaSizes
                            .object(forKey: window)?.sizeValue else {
                        result(nil)
                        break
                    }
                    result([Double(size.width), Double(size.height)])

                default:
                    result(FlutterMethodNotImplemented)
                }
        })
    }
}
