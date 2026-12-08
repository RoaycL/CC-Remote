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

    /// UU Mac tab: control_icon_computer_24 screen glyph, the name and a
    /// 24 pt control_icon_close.
    private final class TabView: NSStackView {
        let icon = NSImageView()
        let name = MdRemoteChromeButton(symbol: nil)
        let close = MdRemoteChromeButton(symbol: "xmark", size: 9)
        private lazy var nameWidth = name.widthAnchor.constraint(equalToConstant: 52)

        override init(frame: NSRect) {
            super.init(frame: frame)
            orientation = .horizontal
            spacing = 2
            edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 0)
            icon.image = NSImage(systemSymbolName: "rectangle", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
            icon.contentTintColor = .secondaryLabelColor
            icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
            name.lineBreakMode = .byTruncatingTail
            name.alignment = .left
            addArrangedSubview(icon)
            addArrangedSubview(name)
            addArrangedSubview(close)
            nameWidth.isActive = true
            close.widthAnchor.constraint(equalToConstant: 24).isActive = true
            wantsLayer = true
            layer?.cornerRadius = 6
        }

        required init?(coder: NSCoder) { return nil }

        func update(_ tab: Tab, closeLabel: String, selected: Bool) {
            let title = tab.unread > 0 ? "\(tab.name) (\(tab.unread))" : tab.name
            if name.title != title {
                name.title = title
                name.toolTip = title
                name.setAccessibilityLabel(title)
                nameWidth.constant = min(135, max(52, name.intrinsicContentSize.width))
            }
            close.toolTip = closeLabel
            close.setAccessibilityLabel("\(closeLabel) \(tab.name)")
            layer?.backgroundColor = selected ? MdPalette.rgb(0x3A7BFC, 0.16).cgColor : nil
        }
    }

    // UU Mac session title bar: control_icon_back_to_main (32x28) before the
    // tabs, icon_window_tab_plus (28x28) after them, and on the right the
    // connection state and fixed_floating_ball_image_normal (24x24, 控制中心).
    // Everything else lives in the 控制中心 menu.
    private let home = MdRemoteChromeButton(symbol: "arrow.up.backward.square", size: 15)
    private let plus = MdRemoteChromeButton(symbol: "plus", size: 14)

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
    private var tabViews: [String: TabView] = [:]
    private var tabCloseLabel = ""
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
        row.addArrangedSubview(home)
        home.widthAnchor.constraint(equalToConstant: 32).isActive = true
        home.heightAnchor.constraint(equalToConstant: 28).isActive = true
        row.addArrangedSubview(strip)
        tabs.addArrangedSubview(plus)
        plus.widthAnchor.constraint(equalToConstant: 28).isActive = true
        plus.heightAnchor.constraint(equalToConstant: 28).isActive = true
        for (action, button) in [("home", home), ("plus", plus)] {
            button.isEnabled = false
            button.onPress = { [weak self] anchor in
                guard let self = self, let id = self.selected else { return }
                self.perform(action, sessionID: id, anchor: anchor)
            }
            buttons[action] = button
        }

        signal.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        signal.alignment = .center
        row.addArrangedSubview(signal)
        signal.widthAnchor.constraint(equalToConstant: 58).isActive = true

        let control = MdRemoteChromeButton(symbol: "switch.2", size: 15)
        control.isEnabled = false
        control.onPress = { [weak self] anchor in
            guard let self = self, let id = self.selected else { return }
            self.perform("controlCenter", sessionID: id, anchor: anchor)
        }
        row.addArrangedSubview(control)
        control.widthAnchor.constraint(equalToConstant: 30).isActive = true
        buttons["controlCenter"] = control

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
                case NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification:
                    // UU Mac: no title bar in fullscreen; the floating ball takes over.
                    self.isHidden = window.styleMask.contains(.fullScreen)
                    self.restoreCanvas()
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
        isHidden = window.styleMask.contains(.fullScreen)
        updateLeadingInset()
        restoreCanvas()
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    private func updateLeadingInset() {
        guard let window = window else { return }
        let inset: CGFloat
        if window.styleMask.contains(.fullScreen) {
            inset = 8
        } else if #available(macOS 26, *),
                  let zoom = window.standardWindowButton(.zoomButton), !zoom.isHidden {
            inset = max(88, convert(zoom.convert(zoom.bounds, to: nil), from: nil).maxX + 8)
        } else {
            inset = 88
        }
        if leading.constant != inset { leading.constant = inset }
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
        let closeLabel = labels["close"] ?? ""
        if rows != nextRows || selected != nextSelected || tabCloseLabel != closeLabel {
            let switched = selected != nextSelected
            rows = nextRows
            selected = nextSelected
            if switched {
                trackedMenu?.cancelTracking()
                panel?.close()
            }
            tabCloseLabel = closeLabel
            updateTabs(closeLabel: closeLabel)
            if switched { restoreCanvas() }
        }
        let ready = args["ready"] as? Bool ?? false
        for (action, button) in buttons {
            if button.toolTip != labels[action] {
                button.toolTip = labels[action]
                button.setAccessibilityLabel(labels[action])
            }
            let enabled = selected != nil && (ready || action != "plus")
            if button.isEnabled != enabled { button.isEnabled = enabled }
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
        let delayText = args["delayText"] as? String ?? delay.map { "\($0) ms" } ?? "—"
        let signalText = args["relative"] as? Bool == true ? "⌘G" : delayText
        if signal.stringValue != signalText { signal.stringValue = signalText }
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
            let title = NSAttributedString(string: signalText, attributes: [
                .font: signal.font ?? NSFont.systemFont(ofSize: 11),
                .foregroundColor: info.isEnabled ? (signal.textColor ?? NSColor.labelColor) : NSColor.secondaryLabelColor,
            ])
            if info.attributedTitle != title { info.attributedTitle = title }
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

    private func updateTabs(closeLabel: String) {
        let ids = Set(rows.map(\.id))
        for id in tabViews.keys.filter({ !ids.contains($0) }) {
            guard let view = tabViews.removeValue(forKey: id) else { continue }
            tabs.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for (index, tab) in rows.enumerated() {
            let view: TabView
            if let existing = tabViews[tab.id] {
                view = existing
            } else {
                view = TabView(frame: .zero)
                let id = tab.id
                view.name.onPress = { [weak self] in self?.perform("select", sessionID: id, anchor: $0) }
                view.name.onContext = { [weak self] in self?.perform("tabMenu", sessionID: id, anchor: $0) }
                view.close.onPress = { [weak self] in self?.perform("close", sessionID: id, anchor: $0) }
                tabViews[id] = view
            }
            view.update(tab, closeLabel: closeLabel, selected: tab.id == selected)
            let arranged = tabs.arrangedSubviews
            if !arranged.indices.contains(index) || arranged[index] !== view {
                // icon_window_tab_plus stays after the last tab.
                if view.superview != nil { tabs.removeArrangedSubview(view) }
                tabs.insertArrangedSubview(view, at: index)
            }
        }
        let size = NSSize(width: tabs.fittingSize.width, height: 32)
        if tabs.frame.size != size { tabs.frame.size = size }
        tabs.layoutSubtreeIfNeeded()
        if let id = selected, let view = tabViews[id] { view.scrollToVisible(view.bounds) }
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
