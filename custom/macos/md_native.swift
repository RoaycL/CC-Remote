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
// MYDESK_NATIVE_END
