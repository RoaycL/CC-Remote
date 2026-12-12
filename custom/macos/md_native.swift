// MYDESK_NATIVE: native AppKit pieces driven from Flutter (custom/macos/md_native.swift).
// Channel "mydesk/native" is registered for the main window and every
// multi-window engine (remote sessions, file transfer).
enum MdNative {
    static func register(_ registrar: FlutterPluginRegistrar,
                         hostChannel: FlutterMethodChannel,
                         releaseRelativeCapture: @escaping () -> Void) {
        MdDockIcon.install()
        if #available(macOS 11, *) { MdFileTransferWindowController.register(registrar) }
        if #available(macOS 11, *) { MdTerminalWindowController.register(registrar) }
        MdDragOverlay.register(registrar)
        if #available(macOS 11, *) {
            registrar.register(MdRemoteConnectingFactory(messenger: registrar.messenger),
                               withId: MdRemoteConnectingFactory.viewType)
        }
        let channel = FlutterMethodChannel(name: "mydesk/native", binaryMessenger: registrar.messenger)
        let rememberWindow = releaseOnClose(registrar) { window in
            releaseRelativeCapture()
            if let window = window {
                (window.contentViewController as? MdShellController)?.stopNativeCore()
                if #available(macOS 11, *) { MdRemoteChrome.detach(from: window) }
                MdNativeAlert.dismiss(in: window, ids: nil)
                if #available(macOS 11, *) {
                    MdSwiftAuthSheet.active(in: window)?.finish(notify: true, restoreFocus: false)
                }
                MdFormSheet.close(in: window)
            }
            MdSettingsWindow.close(ownedBy: channel)
            channel.setMethodCallHandler(nil)
            hostChannel.setMethodCallHandler(nil)
        }
        channel.setMethodCallHandler { [weak registrar, weak channel] call, result in
            guard let registrar = registrar, let channel = channel else { result(nil); return }
            rememberWindow()
            switch call.method {
            case "remoteConnectingAvailable":
                if #available(macOS 11, *) { result(true) } else { result(false) }
            case "remoteChromeAttach":
                guard #available(macOS 11, *),
                      let args = call.arguments as? [String: Any],
                      let height = args["height"] as? NSNumber,
                      height.doubleValue.isFinite, height.doubleValue > 0
                else { result(false); return }
                result(MdRemoteChrome.attach(registrar, height: CGFloat(height.doubleValue),
                                             panels: args["panels"] as? Bool == true,
                                             releaseRelativeCapture: releaseRelativeCapture))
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
            case "shellSwiftUIAvailable":
                result(MdShellController.swiftUIPages)
            case "settingsShow":
                guard #available(macOS 11, *), let parent = registrar.view?.window,
                      parent.contentViewController is MdShellController,
                      MdSettingsWindow.owned(by: channel) else { result(false); return }
                MdSettingsWindow.show(call.arguments as? [String: Any] ?? [:], channel: channel,
                                      parent: parent)
                result(true)
            case "settingsUpdate":
                if MdSettingsWindow.owned(by: channel) {
                    MdSettingsWindow.shared?.update(call.arguments as? [String: Any] ?? [:])
                }
                result(nil)
            case "settingsClose":
                let owned = MdSettingsWindow.shared != nil && MdSettingsWindow.owned(by: channel)
                if owned { MdSettingsWindow.close(ownedBy: channel) }
                result(owned)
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
                MdAboutPanel.shared.show(in: registrar.view?.window as? MainFlutterWindow, options: [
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
                let args = call.arguments as? [String: Any] ?? [:]
                let parent = registrar.view?.window
                if let id = args["remoteSessionID"] as? String,
                   (args["parent"] != nil || !MdRemoteChrome.canShowForm(id, in: parent)) {
                    result(false)
                    return
                }
                if let parent = parent, args["parent"] == nil {
                    if let auth = MdSwiftAuthSheet.active(in: parent) {
                        guard args["replaceExisting"] as? Bool != false else { result(false); return }
                        auth.finish(notify: true)
                    }
                    if MdShellController.swiftUIPages, parent.contentViewController is MdShellController,
                       MdSwiftAuthSheet.show(args, channel: channel, over: parent) {
                        result(true)
                        return
                    }
                }
                result(MdFormSheet.show(args, channel: channel, parent: parent))
            case "sheetUpdate":
                let args = call.arguments as? [String: Any] ?? [:]
                if #available(macOS 11, *), let parent = registrar.view?.window,
                   let auth = MdSwiftAuthSheet.active(in: parent), auth.matches(args["sheet"], channel: channel) {
                    auth.update(args)
                } else {
                    MdFormSheet.update(args, channel: channel)
                }
                result(nil)
            case "sheetClose":
                let token = (call.arguments as? [String: Any])?["sheet"]
                if #available(macOS 11, *), let parent = registrar.view?.window,
                   let auth = MdSwiftAuthSheet.active(in: parent), auth.matches(token, channel: channel) {
                    auth.finish(notify: false)
                } else {
                    MdFormSheet.close(token, channel: channel)
                }
                result(true)
            case "toast":
                guard let args = call.arguments as? [String: Any],
                      let window = registrar.view?.window, window.isVisible else {
                    result(false)
                    return
                }
                MdToast.show(args["text"] as? String ?? "",
                             seconds: (args["seconds"] as? NSNumber)?.doubleValue ?? 3, on: window)
                result(true)
            case "mainWindowFront":
                registrar.view?.window?.makeKeyAndOrderFront(nil)
                result(nil)
            case "shellImage":
                (registrar.view?.window?.contentViewController as? MdShellController)?
                    .setImage(call.arguments as? [String: Any])
                result(nil)
            case "shellIncomingTimers":
                (registrar.view?.window?.contentViewController as? MdShellController)?
                    .updateIncomingTimers(call.arguments as? [String: Any])
                result(nil)
            case "shellUpdate":
                guard let shell = registrar.view?.window?.contentViewController as? MdShellController else {
                    result(false)
                    return
                }
                result(shell.update(call.arguments as? [String: Any], channel: channel))
            case "nativeBootstrapReport":
                result((call.arguments as? String).flatMap(MdNativeCore.bootstrapReport))
            case "alert":
                guard let args = call.arguments as? [String: Any],
                      let window = registrar.view?.window else {
                    result(nil)
                    return
                }
                if args["sessionCard"] != nil {
                    if #available(macOS 11, *) {
                        MdRemoteChrome.showSessionDialog(args, in: window, result: result)
                    } else { result(nil) }
                    return
                }
                if args["style"] as? String == "remote-password" {
                    if #available(macOS 11, *), MdShellController.swiftUIPages,
                       MdRemotePasswordPrompt.show(args, from: window, over: NSApp.windows.first(where: {
                           $0 is MainFlutterWindow && $0.contentViewController is MdShellController
                       }), done: { result($0) }) {
                        return
                    }
                    result(nil)
                    return
                }
                // On top of a form sheet, if one is up; behind an alert
                // that is already showing (one alert per window at a time).
                if args["parent"] as? String == "settings" {
                    guard MdSettingsWindow.owned(by: channel),
                          let settings = MdSettingsWindow.shared?.window, settings.isVisible
                    else { result(nil); return }
                    MdNativeAlert.show(args, in: settings) { result($0) }
                    return
                }
                MdNativeAlert.show(args, in: window) { result($0) }
            case "touchIdAvailable":
                var error: NSError?
                result(LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                                                     error: &error))
            case "touchIdVerify":
                // UU 触控 ID: guards the saved lock-screen passwords and the
                // client lock. "ok", "cancel" or "unavailable".
                let reason = ((call.arguments as? [String: Any])?["reason"] as? String) ?? ""
                let context = LAContext()
                var error: NSError?
                // Touch ID, or the Mac's login password when no finger can
                // be read (lid closed, external keyboard).
                guard context.canEvaluatePolicy(.deviceOwnerAuthentication,
                                                error: &error) else {
                    result("unavailable")
                    return
                }
                context.evaluatePolicy(.deviceOwnerAuthentication,
                                       localizedReason: reason) { ok, _ in
                    DispatchQueue.main.async { result(ok ? "ok" : "cancel") }
                }
            case "dismissAlerts":
                if let window = registrar.view?.window {
                    let ids = (call.arguments as? [String: Any])?["ids"] as? [String]
                    if #available(macOS 11, *) {
                        MdRemotePasswordPrompt.dismiss(in: window, ids: ids)
                        MdRemoteChrome.dismissSessionDialog(in: window, ids: ids)
                    }
                    MdNativeAlert.dismiss(in: window, ids: ids)
                }
                result(nil)
            default:
                result(FlutterMethodNotImplemented)
            }
        }
    }

    static func releaseOnClose(_ registrar: FlutterPluginRegistrar,
                               cleanup: @escaping (NSWindow?) -> Void) -> () -> Void {
        weak var owner = registrar.view?.window
        let center = NotificationCenter.default
        var observers: [NSObjectProtocol] = []
        let finish: (NSWindow?) -> Void = { window in
            guard !observers.isEmpty else { return }
            observers.forEach { center.removeObserver($0) }
            observers.removeAll()
            cleanup(window)
        }
        observers = [
            center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) {
                [weak registrar] note in
                guard let window = owner ?? registrar?.view?.window, window === note.object as? NSWindow else { return }
                finish(window)
            },
            center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) {
                [weak registrar] _ in finish(owner ?? registrar?.view?.window)
            },
        ]
        return { [weak registrar] in
            if let window = registrar?.view?.window { owner = window }
        }
    }
}

/// Builds an NSMenu from the Flutter menu tree and pops it up next to an
/// anchor rect (Flutter logical coordinates, origin top-left of the view).
/// Returns the chosen item id, or nil when dismissed.
final class MdNativeMenu: NSObject {
    private var chosen: Int?

    // Generated from the same filled outlines as the Windows PathIcon table.
    private static let openIconShapes: [String: [[[Double]]]] = {
        guard let framework = Bundle.main.privateFrameworksURL?
                .appendingPathComponent("App.framework"),
              let resources = Bundle(url: framework)?.resourceURL,
              let data = try? Data(contentsOf: resources.appendingPathComponent(
                "flutter_assets/assets/mydesk_icons/native-session-paths.json")),
              let shapes = try? JSONDecoder().decode([String: [[[Double]]]].self,
                                                       from: data) else { return [:] }
        return shapes
    }()

    static func openIcon(_ name: String, size: CGFloat, destructive: Bool = false) -> NSImage? {
        guard let contours = openIconShapes[name] else { return nil }
        let icon = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let path = CGMutablePath()
            for contour in contours {
                let points = contour.compactMap { point -> CGPoint? in
                    guard point.count == 2, point.allSatisfy({ $0.isFinite }) else { return nil }
                    return CGPoint(x: rect.minX + CGFloat(point[0]) * rect.width / 24,
                                   y: rect.minY + CGFloat(point[1]) * rect.height / 24)
                }
                guard points.count >= 3 else { continue }
                path.addLines(between: points)
                path.closeSubpath()
            }
            context.saveGState()
            context.setFillColor((destructive ? NSColor.systemRed : NSColor.black).cgColor)
            context.addPath(path)
            context.fillPath(using: .evenOdd)
            context.restoreGState()
            return true
        }
        icon.isTemplate = !destructive
        return icon
    }

    private static func setImage(_ item: NSMenuItem, from node: [String: Any]) {
        if let name = node["openIcon"] as? String,
           let icon = openIcon(name, size: 16, destructive: node["destructive"] as? Bool == true) {
            item.image = icon
        } else if let symbol = node["symbol"] as? String, #available(macOS 11.0, *) {
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        }
        // macOS 27 defaults to automatic visibility. Keep older SDKs building.
        let visibility = Selector(("setPreferredImageVisibility:"))
        if item.image != nil && item.responds(to: visibility) {
            item.setValue(1, forKey: "preferredImageVisibility")
        }
    }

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
    static func popUp(_ items: [[String: Any]], below view: NSView, alignLeft: Bool,
                      tracking: ((NSMenu) -> Void)? = nil) -> Int? {
        let target = MdNativeMenu()
        let menu = target.build(items)
        tracking?(menu)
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
                if node["openIcon"] != nil { Self.setImage(item, from: node) }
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
        Self.setImage(item, from: node)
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
/// A short message near the bottom of a window (Flutter's showToast):
/// a HUD child window that ignores the mouse and fades out by itself.
final class MdToast {
    private static var current: NSWindow?
    private static var hideWork: DispatchWorkItem?

    static func show(_ text: String, seconds: Double, on parent: NSWindow) {
        guard !text.isEmpty else { return }
        hideWork?.cancel()
        if let old = current { old.parent?.removeChildWindow(old); old.orderOut(nil) }

        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 13)
        label.textColor = .labelColor
        label.alignment = .center
        label.preferredMaxLayoutWidth = 320
        let size = label.fittingSize
        let width = ceil(min(size.width, 320)) + 32
        let height = ceil(label.fittingSize.height) + 20
        label.frame = NSRect(x: 16, y: 10, width: width - 32, height: height - 20)

        let hud = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        hud.material = .windowBackground
        hud.state = .active
        hud.wantsLayer = true
        hud.layer?.cornerRadius = 8
        hud.layer?.masksToBounds = true
        hud.addSubview(label)

        let frame = parent.frame
        // Flutter's default alignment (0, 0.8): 90 % down the window.
        let origin = NSPoint(x: frame.midX - width / 2, y: frame.minY + frame.height * 0.1 - height / 2)
        let toast = NSWindow(contentRect: NSRect(origin: origin, size: hud.frame.size),
                             styleMask: .borderless, backing: .buffered, defer: false)
        toast.isOpaque = false
        toast.backgroundColor = .clear
        toast.hasShadow = true
        toast.ignoresMouseEvents = true
        toast.isReleasedWhenClosed = false
        toast.contentView = hud
        toast.alphaValue = 0
        parent.addChildWindow(toast, ordered: .above)
        current = toast
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; toast.animator().alphaValue = 1 }

        let work = DispatchWorkItem { [weak toast] in
            guard let toast = toast else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; toast.animator().alphaValue = 0 }) {
                toast.parent?.removeChildWindow(toast)
                toast.orderOut(nil)
                if current === toast { current = nil }
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(1, seconds), execute: work)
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
    private var restartArgs: [String: Any]?
    private var restartPanel: NSWindow?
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
        if args["style"] as? String == "device-restart" { sheet.restartArgs = args }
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
            ) { [weak lane] _ in
                guard let lane = lane else { return }
                lane.closing = true
                for waiting in lane.waiting { waiting.finish(button: -1) }
                lane.waiting.removeAll()
                if let current = lane.current {
                    current.dismissed = true
                    if !current.dismissPresented(restoreFocus: false) {
                        lane.current = nil
                        current.finish(button: -1)
                    }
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
        if #available(macOS 11, *), let auth = MdSwiftAuthSheet.active(in: root) { target = auth }
        if !MdFormSheet.dismissRemoteForm(in: root) {
            while let attached = target.attachedSheet { target = attached }
        }
        let complete: (Int) -> Void = { [weak root] index in
            sheet.restartPanel = nil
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
        if #available(macOS 11, *), let args = sheet.restartArgs, MdShellController.swiftUIPages,
           target === root, root.contentViewController is MdShellController,
           let panel = MdSwiftRestartPanel.show(args, over: root, reply: complete) {
            sheet.restartPanel = panel
            return
        }
        sheet.alert.beginSheetModal(for: target) { response in
            complete(response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue)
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
            _ = current.dismissPresented()
        }
    }

    private func dismissPresented(restoreFocus: Bool = true) -> Bool {
        if #available(macOS 11, *), let panel = restartPanel as? MdSwiftRestartPanel {
            panel.finish(button: -1, restoreFocus: restoreFocus)
            return true
        }
        guard let parent = alert.window.sheetParent else { return false }
        parent.endSheet(alert.window, returnCode: .abort)
        return true
    }

    /// Drawn here (not UU's asset): blue #539EFD→#3C82F7 disc, white rim,
    /// soft shadow and a white exclamation mark; 66 pt like UU's.
    static let noticeIcon: NSImage = NSImage(size: NSSize(width: 66, height: 66),
                                             flipped: false) { rect in
        let disc = rect.insetBy(dx: 4.5, dy: 4.5)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: disc).fill()
        NSGraphicsContext.restoreGraphicsState()
        let inner = NSBezierPath(ovalIn: disc.insetBy(dx: 2.5, dy: 2.5))
        NSGradient(starting: NSColor(srgbRed: 0x53 / 255.0, green: 0x9E / 255.0,
                                     blue: 0xFD / 255.0, alpha: 1),
                   ending: NSColor(srgbRed: 0x3C / 255.0, green: 0x82 / 255.0,
                                   blue: 0xF7 / 255.0, alpha: 1))?
            .draw(in: inner, angle: -90)
        NSColor.white.setFill()
        let cx = rect.midX
        NSBezierPath(roundedRect: NSRect(x: cx - 3, y: rect.midY - 5, width: 6, height: 20),
                     xRadius: 3, yRadius: 3).fill()
        NSBezierPath(ovalIn: NSRect(x: cx - 3.5, y: rect.midY - 16, width: 7, height: 7)).fill()
        return true
    }

    private func configure(_ args: [String: Any]) {
        alert.messageText = args["title"] as? String ?? ""
        alert.informativeText = args["message"] as? String ?? ""
        switch args["style"] as? String {
        case "warning", "device-restart": alert.alertStyle = .warning
        case "critical": alert.alertStyle = .critical
        case "notice":
            // UU's icon_alert_warning look: a white-rimmed blue disc with "!".
            alert.alertStyle = .informational
            alert.icon = Self.noticeIcon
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
            field.setAccessibilityLabel(field.placeholderString ?? alert.messageText)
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
            let suffix = countdown["suffix"] as? String ?? " ({0}s)"
            button.title = titles[index] + suffix.replacingOccurrences(of: "{0}", with: String(seconds))
            startCountdown = { [weak self] in
                self?.runCountdown(button, titles[index], seconds, auto, suffix)
            }
        }
    }

    private func runCountdown(_ button: NSButton, _ title: String, _ start: Int, _ auto: Bool,
                              _ suffix: String) {
        var seconds = start
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self, weak button] timer in
            guard let button = button else { timer.invalidate(); return }
            seconds -= 1
            if seconds > 0 {
                button.title = title + suffix.replacingOccurrences(of: "{0}", with: String(seconds))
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

/// ⌘Q and Dock Quit wait for the remote-control worker to stop. System
/// shutdown and app-initiated quits (including updates) use normal termination.
enum MdQuit {
    private static var pausing = false
    private static var allowsTermination = false

    private typealias Fn = @convention(c) () -> Bool

    private static func symbol(_ name: String) -> Fn? {
        guard let pointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return unsafeBitCast(pointer, to: Fn.self)
    }

    /// The system asks every app to quit at logout, restart and shutdown
    /// (the reason is a parameter of the quit event; older systems sent it
    /// as an attribute).
    private static var systemQuit: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == kCoreEventClass, event.eventID == kAEQuitApplication,
              let reason = event.paramDescriptor(forKeyword: kAEQuitReason)
                  ?? event.attributeDescriptor(forKeyword: kAEQuitReason) else { return false }
        return [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAEShowShutdownDialog,
                kAERestart, kAEShutDown].contains(reason.enumCodeValue)
    }

    /// A quit the app makes itself: never asks to pause the service.
    static func terminateProgrammatically(_ app: NSApplication) {
        allowsTermination = true
        app.terminate(nil)
    }

    static func shouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        if allowsTermination || systemQuit || symbol("md_quit_is_programmatic")?() != false {
            return .terminateNow
        }
        guard let quit = symbol("md_quit_services_for_run") else { return .terminateNow }
        guard !pausing else { return .terminateCancel }
        // UU Remote: 退出后将无法远控此设备，是否继续退出？
        if let confirm = symbol("md_confirm_quit"), !confirm() { return .terminateCancel }
        pausing = true
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = quit()
            DispatchQueue.main.async {
                pausing = false
                if ok { terminateProgrammatically(app) }
            }
        }
        return .terminateCancel
    }
}
/// The Dock icon follows the windows: closing the main window only hides it
/// (common.dart via custom/apply.py), so with no window left on screen the
/// app turns into an accessory (no Dock icon, still running); the first
/// window that becomes key again brings the icon back.
/// The connection window of the controlled side (--cm process) acts on the
/// first click even while inactive, so a click sent by the controlling side
/// does not only activate it.
enum MdClickThrough {
    private static let enabled = CommandLine.arguments.dropFirst().first == "--cm"

    static func prepare(_ window: NSWindow, for event: NSEvent) {
        guard enabled, event.type == .leftMouseDown, !window.isKeyWindow,
              window.canBecomeKey else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

enum MdDockIcon {
    private static var installed = false
    private static var checkPending = false
    /// The controlled side's connection window (--cm process) never gets a
    /// Dock icon of its own: like UU there is one app icon, and a same-account
    /// session's hidden CM window cannot be brought up from a second icon.
    private static let cmProcess = CommandLine.arguments.dropFirst().first == "--cm"

    static func install() {
        guard !installed else { return }
        installed = true
        if cmProcess {
            NSApp.setActivationPolicy(.accessory)
            return
        }
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { _ in
            show()
        }
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification,
                     NSWindow.didMiniaturizeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in scheduleCheck() }
        }
    }

    /// Launching the running app again with nothing on screen.
    /// Dock icon click or launching the running app again: bring back the
    /// main window when it is hidden or minimized (upstream only handles
    /// this for the --server/--tray processes).
    static func reopen() {
        guard !cmProcess else { return }
        guard let window = NSApp.windows.first(where: { $0 is MainFlutterWindow }) else { return }
        // Visible but buried (behind a session window, another Space): raise
        // it too, as UU's Dock icon always brings up the main window.
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        show()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private static func show() {
        guard !cmProcess, NSApp.activationPolicy() != .regular else { return }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// A user-facing window: titled, top-level, not a panel or sheet.
    private static var hasWindow: Bool {
        NSApp.windows.contains { window in
            (window.isVisible || window.isMiniaturized) && window.styleMask.contains(.titled)
                && !(window is NSPanel) && !window.isSheet && window.parent == nil
        }
    }

    /// Hiding a window posts no notification of its own; look once the
    /// close/hide that resigned key has finished.
    private static func scheduleCheck() {
        guard !checkPending else { return }
        checkPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            checkPending = false
            guard NSApp.activationPolicy() == .regular, !hasWindow else { return }
            NSApp.setActivationPolicy(.accessory)
        }
    }
}
// MYDESK_NATIVE_END
