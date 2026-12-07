import Cocoa
import FlutterMacOS

@available(macOS 11, *)
final class MdRemoteChrome: NSVisualEffectView {
    private struct Tab: Equatable {
        let id: String
        let name: String
        let unread: Int

        init?(_ row: [String: Any]) {
            guard let id = row["sessionID"] as? String, let name = row["name"] as? String else {
                return nil
            }
            self.id = id
            self.name = name
            unread = row["unread"] as? Int ?? 0
        }
    }

    private static let tools = [
        ("display", "display"), ("control", "slider.horizontal.3"),
        ("files", "folder"), ("chat", "bubble.left"),
        ("more", "ellipsis"), ("close", "power"),
    ]

    private weak var flutterResponder: NSView?
    private let channel: FlutterMethodChannel
    private let releaseRelativeCapture: () -> Void
    private let strip = MdRemoteTabScrollView()
    private let tabs = NSStackView()
    private let signal = NSTextField(labelWithString: "")
    private let info = MdRemoteChromeButton(symbol: nil)
    private var panelsEnabled = false
    private var panel: MdRemotePanel?
    private weak var trackedMenu: NSMenu?
    private let leading: NSLayoutConstraint
    private var buttons: [String: MdRemoteChromeButton] = [:]
    private var observers: [NSObjectProtocol] = []
    private var rows: [Tab] = []
    private var selected: String?
    private var pending: (sessionID: String, anchor: NSView)?
    private var canvasFocused: Bool?
    private var sheetBeginning = false
    private var closing = false
    private var lastSnapshot: NSDictionary?

    static func attach(_ registrar: FlutterPluginRegistrar, height: CGFloat, panels: Bool,
                       releaseRelativeCapture: @escaping () -> Void) -> Bool {
        guard Thread.isMainThread, let responder = registrar.view, responder.acceptsFirstResponder,
              let controller = responder.window?.contentViewController as? FlutterViewController
        else { return false }
        let root = controller.view
        guard (responder === root || responder.isDescendant(of: root)),
              root.bounds.width > 0, root.bounds.height >= height else { return false }
        if root.subviews.contains(where: { $0 is MdRemoteChrome }) { return true }
        let bar = MdRemoteChrome(root: root, responder: responder, messenger: registrar.messenger,
                                 height: height, releaseRelativeCapture: releaseRelativeCapture)
        if bar.window == nil || (panels && !bar.enablePanels()) {
            bar.channel.setMethodCallHandler(nil)
            bar.removeFromSuperview()
            return false
        }
        bar.observeWindow()
        return true
    }

    static func detach(from window: NSWindow) {
        guard let bar = chrome(in: window), !bar.closing else { return }
        bar.closing = true
        bar.publishFocus(false)
        bar.trackedMenu?.cancelTracking()
        bar.panel?.close()
        bar.pending = nil
        bar.channel.setMethodCallHandler(nil)
        bar.observers.forEach { NotificationCenter.default.removeObserver($0) }
        bar.observers.removeAll()
        bar.removeFromSuperview()
    }

    private init(root: NSView, responder: NSView, messenger: FlutterBinaryMessenger,
                 height: CGFloat, releaseRelativeCapture: @escaping () -> Void) {
        self.releaseRelativeCapture = releaseRelativeCapture
        let row = NSStackView()
        leading = row.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 88)
        channel = FlutterMethodChannel(name: "mydesk/remote_chrome", binaryMessenger: messenger)
        super.init(frame: .zero)

        flutterResponder = responder
        if #available(macOS 26, *) { material = .windowBackground }
        else { material = .titlebar }
        blendingMode = .withinWindow
        translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(self, positioned: .above, relativeTo: nil)
        row.orientation = .horizontal
        row.spacing = 4
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            leading, topAnchor.constraint(equalTo: root.topAnchor),
            leadingAnchor.constraint(equalTo: root.leadingAnchor),
            trailingAnchor.constraint(equalTo: root.trailingAnchor),
            heightAnchor.constraint(equalToConstant: height),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            strip.heightAnchor.constraint(equalToConstant: 32),
        ])

        tabs.orientation = .horizontal
        tabs.alignment = .centerY
        tabs.spacing = 3
        strip.drawsBackground = false
        strip.hasHorizontalScroller = true
        strip.autohidesScrollers = true
        strip.scrollerStyle = .overlay
        strip.documentView = tabs
        row.addArrangedSubview(strip)

        signal.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        signal.alignment = .center
        row.addArrangedSubview(signal)
        signal.widthAnchor.constraint(equalToConstant: 58).isActive = true

        for (action, symbol) in Self.tools {
            let button = MdRemoteChromeButton(symbol: symbol)
            button.isEnabled = false
            button.onPress = { [weak self] anchor in
                guard let self = self, let id = self.selected else { return }
                self.perform(action, sessionID: id, anchor: anchor)
            }
            row.addArrangedSubview(button)
            let width = button.widthAnchor.constraint(equalToConstant: 30)
            width.priority = .defaultHigh
            width.isActive = true
            buttons[action] = button
        }
        buttons["close"]?.contentTintColor = MdPalette.danger

        channel.setMethodCallHandler { [weak self] call, result in
            guard let self = self, !self.closing else { result(nil); return }
            let args = call.arguments as? [String: Any] ?? [:]
            switch call.method {
            case "snapshot":
                self.update(args)
                result(nil)
            case "menu":
                self.showMenu(args, result: result)
            case "panel":
                self.showPanel(args, result: result)
            case "panelUpdate":
                if args["sessionID"] as? String == self.pending?.sessionID {
                    self.panel?.update(args)
                }
                result(nil)
            case "panelDismiss":
                DispatchQueue.main.async { [weak self] in
                    if let self = self, args["sessionID"] as? String == self.pending?.sessionID {
                        self.panel?.close()
                    }
                    result(nil)
                }
            case "canvas":
                self.restoreCanvas()
                result(nil)
            default:
                result(FlutterMethodNotImplemented)
            }
        }
    }

    required init?(coder: NSCoder) { return nil }

    private func observeWindow() {
        guard let window = window else { return }
        let nc = NotificationCenter.default
        observers = [
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
            NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification,
            NSWindow.didResizeNotification,
            NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification,
            NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
        ].map { name in
            nc.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                guard let self = self else { return }
                switch name {
                case NSWindow.willBeginSheetNotification:
                    self.sheetBeginning = true
                    self.publishFocus(false)
                    self.trackedMenu?.cancelTracking()
                    self.panel?.close()
                case NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification:
                    self.publishFocus(false)
                    self.trackedMenu?.cancelTracking()
                    self.panel?.close()
                case NSWindow.didResizeNotification:
                    self.updateLeadingInset()
                case NSWindow.didEndSheetNotification:
                    self.sheetBeginning = false
                    DispatchQueue.main.async { [weak self] in self?.restoreCanvas() }
                case NSWindow.didResignKeyNotification:
                    self.publishFocus(false)
                    self.trackedMenu?.cancelTracking()
                default:
                    self.restoreCanvas()
                    self.updateLeadingInset()
                }
            }
        }
        updateLeadingInset()
        restoreCanvas()
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    private func updateLeadingInset() {
        guard let window = window else { return }
        if window.styleMask.contains(.fullScreen) {
            leading.constant = 8
        } else if #available(macOS 26, *),
                  let zoom = window.standardWindowButton(.zoomButton), !zoom.isHidden {
            leading.constant = max(88, convert(zoom.convert(zoom.bounds, to: nil), from: nil).maxX + 8)
        } else {
            leading.constant = 88
        }
    }

    private var canUseCanvas: Bool {
        guard let window = window else { return false }
        return !closing && window.isKeyWindow && !sheetBeginning && window.attachedSheet == nil && pending == nil
    }

    private func publishFocus(_ focused: Bool) {
        if !focused { releaseRelativeCapture() }
        guard canvasFocused != focused else { return }
        canvasFocused = focused
        channel.invokeMethod("canvasFocus", arguments: focused)
    }

    private func restoreCanvas() {
        guard canUseCanvas, let window = window else { return }
        guard let target = flutterResponder, target.window === window else {
            publishFocus(false)
            return
        }
        if window.firstResponder !== target { _ = window.makeFirstResponder(target) }
        publishFocus(window.firstResponder === target)
    }

    override func mouseDown(with event: NSEvent) {
        if let window = window, !window.styleMask.contains(.fullScreen) {
            window.performDrag(with: event)
        }
    }

    private func update(_ args: [String: Any]) {
        let snapshot = NSDictionary(dictionary: args)
        guard lastSnapshot != snapshot else { return }
        lastSnapshot = snapshot
        let nextRows = (args["tabs"] as? [[String: Any]] ?? []).compactMap(Tab.init)
        let nextSelected = args["selected"] as? String
        let labels = args["labels"] as? [String: String] ?? [:]
        if rows != nextRows || selected != nextSelected {
            let switched = selected != nextSelected
            rows = nextRows
            selected = nextSelected
            if switched {
                trackedMenu?.cancelTracking()
                panel?.close()
            }
            rebuildTabs(closeLabel: labels["close"] ?? "")
            if switched { restoreCanvas() }
        }
        let ready = args["ready"] as? Bool ?? false
        for (action, button) in buttons {
            button.toolTip = labels[action]
            button.setAccessibilityLabel(labels[action])
            button.isEnabled = selected != nil && (ready || action == "close" || action == "more")
        }
        if panelsEnabled {
            if !ready || (pending != nil && pending?.sessionID != selected) {
                panel?.close()
                if let window = window { _ = MdFormSheet.dismissRemoteForm(in: window) }
            }
            info.isEnabled = selected != nil && ready
            info.toolTip = args["status"] as? String
            info.setAccessibilityLabel(labels["info"])
        }
        let delay = args["delay"] as? Int
        signal.stringValue = args["relative"] as? Bool == true
            ? "⌘G" : (delay.map { "\($0) ms" } ?? "—")
        signal.toolTip = args["status"] as? String
        signal.setAccessibilityLabel(signal.toolTip)
        switch delay {
        case let value? where value <= 120:
            signal.textColor = MdPalette.color(0x00B675, 0x00B675)
        case let value? where value <= 250:
            signal.textColor = MdPalette.color(0xE57C00, 0xE57C00)
        case .some:
            signal.textColor = MdPalette.color(0xED293A, 0xED293A)
        case .none:
            signal.textColor = .secondaryLabelColor
        }
        if panelsEnabled {
            info.attributedTitle = NSAttributedString(string: signal.stringValue, attributes: [
                .font: signal.font ?? NSFont.systemFont(ofSize: 11),
                .foregroundColor: info.isEnabled ? (signal.textColor ?? NSColor.labelColor) : NSColor.secondaryLabelColor,
            ])
        }
    }

    private func enablePanels() -> Bool {
        if panelsEnabled { return true }
        guard let row = subviews.compactMap({ $0 as? NSStackView }).first,
              let index = row.arrangedSubviews.firstIndex(of: signal) else { return false }
        panelsEnabled = true
        row.removeArrangedSubview(signal)
        signal.removeFromSuperview()
        row.insertArrangedSubview(info, at: index)
        info.widthAnchor.constraint(equalToConstant: 58).isActive = true
        info.isEnabled = false
        info.onPress = { [weak self] anchor in
            guard let self = self, let id = self.selected else { return }
            self.perform("info", sessionID: id, anchor: anchor)
        }
        return true
    }

    private func canPresentPanel(_ id: String) -> Bool {
        guard !closing, panelsEnabled, let pending = pending, pending.sessionID == id,
              selected == id, let window = window, window.isKeyWindow,
              pending.anchor.window === window, !sheetBeginning, window.attachedSheet == nil
        else { return false }
        return true
    }

    private static func chrome(in window: NSWindow?) -> MdRemoteChrome? {
        window?.contentViewController?.view.subviews.compactMap { $0 as? MdRemoteChrome }.first
    }

    static func canCaptureRelativeMouse(in window: NSWindow?) -> Bool {
        guard let window = window else { return false }
        return chrome(in: window)?.canUseCanvas ?? true
    }

    static func canShowForm(_ id: String, in window: NSWindow?) -> Bool {
        let chrome = chrome(in: window)
        return chrome?.canPresentPanel(id) == true && chrome?.panel == nil
    }

    private func showPanel(_ args: [String: Any], result: @escaping FlutterResult) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.closing, let window = self.window,
                  window.isKeyWindow, !self.sheetBeginning, window.attachedSheet == nil
            else { result(-1); return }
            guard let id = args["sessionID"] as? String,
                  self.canPresentPanel(id), self.panel == nil, let anchor = self.pending?.anchor
            else { result(nil); return }
            let panel = MdRemotePanel(args) { [weak self] answer in
                self?.panel = nil
                DispatchQueue.main.async { [weak self] in
                    if let choice = answer, choice >= 0, self?.canPresentPanel(id) != true {
                        result(-1)
                    } else {
                        result(answer)
                    }
                }
            }
            self.panel = panel
            panel.show(below: anchor)
        }
    }

    private func rebuildTabs(closeLabel: String) {
        for view in tabs.arrangedSubviews {
            tabs.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        var selectedView: NSView?
        for tab in rows {
            let group = NSStackView()
            group.orientation = .horizontal
            group.spacing = 2
            let name = MdRemoteChromeButton(symbol: nil)
            name.title = tab.unread > 0 ? "\(tab.name) (\(tab.unread))" : tab.name
            name.toolTip = name.title
            name.setAccessibilityLabel(name.title)
            name.lineBreakMode = .byTruncatingTail
            name.alignment = .left
            name.onPress = { [weak self] in self?.perform("select", sessionID: tab.id, anchor: $0) }
            name.onContext = { [weak self] in self?.perform("tabMenu", sessionID: tab.id, anchor: $0) }
            name.widthAnchor.constraint(equalToConstant: min(135, max(52, name.intrinsicContentSize.width))).isActive = true
            group.addArrangedSubview(name)

            let close = MdRemoteChromeButton(symbol: "xmark", size: 9)
            close.toolTip = closeLabel
            close.setAccessibilityLabel("\(closeLabel) \(tab.name)")
            close.widthAnchor.constraint(equalToConstant: 22).isActive = true
            close.onPress = { [weak self] in self?.perform("close", sessionID: tab.id, anchor: $0) }
            group.addArrangedSubview(close)
            if tab.id == selected {
                group.wantsLayer = true
                group.layer?.backgroundColor = MdPalette.rgb(0x3A7BFC, 0.16).cgColor
                group.layer?.cornerRadius = 6
                selectedView = group
            }
            tabs.addArrangedSubview(group)
        }
        tabs.frame.size = NSSize(width: tabs.fittingSize.width, height: 32)
        tabs.layoutSubtreeIfNeeded()
        if let selectedView = selectedView { selectedView.scrollToVisible(selectedView.bounds) }
    }

    private func perform(_ action: String, sessionID: String, anchor: NSView) {
        guard canUseCanvas else { return }
        pending = (sessionID, anchor)
        publishFocus(false)
        channel.invokeMethod("action", arguments: ["sessionID": sessionID, "action": action]) {
            [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self = self, !self.closing else { return }
                self.pending = nil
                self.restoreCanvas()
            }
        }
    }

    private func showMenu(_ args: [String: Any], result: @escaping FlutterResult) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.closing, let window = self.window,
                  window.isKeyWindow, !self.sheetBeginning, window.attachedSheet == nil,
                  let pending = self.pending, args["sessionID"] as? String == pending.sessionID,
                  self.rows.contains(where: { $0.id == pending.sessionID })
            else { result(-1); return }
            guard pending.anchor.window === window, let items = args["items"] as? [[String: Any]]
            else { result(nil); return }
            let choice = MdNativeMenu.popUp(items, below: pending.anchor, alignLeft: false) {
                self.trackedMenu = $0
            }
            self.trackedMenu = nil
            guard !self.closing, window.isKeyWindow, !self.sheetBeginning, window.attachedSheet == nil
            else { result(-1); return }
            result(choice ?? -1)
        }
    }
}

@available(macOS 11, *)
private final class MdRemoteChromeButton: NSButton {
    var onPress: ((NSView) -> Void)?
    var onContext: ((NSView) -> Void)?

    init(symbol: String?, size: CGFloat = 16) {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        font = .systemFont(ofSize: 13, weight: .medium)
        if let symbol = symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: size, weight: .medium))
            imagePosition = .imageOnly
        }
        target = self
        action = #selector(pressed)
    }

    required init?(coder: NSCoder) { return nil }
    override var acceptsFirstResponder: Bool { false }
    @objc private func pressed() { onPress?(self) }

    override func rightMouseDown(with event: NSEvent) {
        if let onContext = onContext { onContext(self) }
        else { super.rightMouseDown(with: event) }
    }
}

private final class MdRemoteTabScrollView: NSScrollView {
    override var acceptsFirstResponder: Bool { false }
}
