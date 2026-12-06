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
                MdSettingsWindow.show(call.arguments as? [String: Any] ?? [:], channel: channel,
                                      parent: registrar.view?.window)
                result(true)
            case "settingsUpdate":
                MdSettingsWindow.shared?.update(call.arguments as? [String: Any] ?? [:])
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
                result(nil)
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
                // On top of a form sheet, if one is up (a window's second
                // sheet would wait for the first to close).
                var target = window
                while let sheet = target.attachedSheet { target = sheet }
                MdNativeAlert.show(args, on: target) { result($0) }
            case "dismissAlerts":
                // The window and its stacked sheets, bottom first.
                var chain: [NSWindow] = []
                var window = registrar.view?.window
                while let current = window {
                    chain.append(current)
                    window = current.attachedSheet
                }
                // With "ids", start at the lowest alert among them; the ones
                // stacked above it go too (they would be left hanging).
                var start = 0
                if let ids = (call.arguments as? [String: Any])?["ids"] as? [String] {
                    guard let index = chain.firstIndex(where: {
                        MdNativeAlert.id(on: $0).map(ids.contains) == true
                    }) else {
                        result(nil)
                        return
                    }
                    start = index
                }
                for current in chain[start...].reversed() { MdNativeAlert.dismiss(on: current) }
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
    private static var live: [ObjectIdentifier: MdNativeAlert] = [:]
    private let alert = NSAlert()
    private var alertId = ""
    private var field: NSTextField?
    private var timer: Timer?

    static func show(_ args: [String: Any], on window: NSWindow,
                     done: @escaping ([String: Any]) -> Void) {
        dismiss(on: window)
        let sheet = MdNativeAlert()
        sheet.alertId = args["id"] as? String ?? ""
        sheet.configure(args)
        let key = ObjectIdentifier(window)
        live[key] = sheet
        sheet.alert.beginSheetModal(for: window) { response in
            sheet.timer?.invalidate()
            if live[key] === sheet { live[key] = nil }
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            let count = sheet.alert.buttons.count
            done([
                "button": index >= 0 && index < count ? index : -1,
                "text": sheet.field?.stringValue ?? "",
                "checked": sheet.alert.suppressionButton?.state == .on,
            ])
        }
        if let field = sheet.field {
            sheet.alert.window.makeFirstResponder(field)
        }
    }

    static func id(on window: NSWindow) -> String? {
        live[ObjectIdentifier(window)]?.alertId
    }

    static func dismiss(on window: NSWindow) {
        guard let sheet = live.removeValue(forKey: ObjectIdentifier(window)) else { return }
        sheet.timer?.invalidate()
        window.endSheet(sheet.alert.window, returnCode: .abort)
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
        if let cancel = args["cancel"] as? Int, cancel < alert.buttons.count {
            alert.buttons[cancel].keyEquivalent = "\u{1b}"
        }
        if let destructive = args["destructive"] as? Int, destructive < alert.buttons.count,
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
           let index = countdown["index"] as? Int, index < titles.count,
           var seconds = countdown["seconds"] as? Int, seconds > 0 {
            let button = alert.buttons[index]
            let auto = countdown["auto"] as? Bool == true
            button.title = "\(titles[index]) (\(seconds)s)"
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self, weak button] timer in
                guard let button = button else { timer.invalidate(); return }
                seconds -= 1
                if seconds > 0 {
                    button.title = "\(titles[index]) (\(seconds)s)"
                    return
                }
                timer.invalidate()
                button.title = titles[index]
                if auto, self != nil { button.performClick(nil) }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }
}
// MYDESK_NATIVE_END
