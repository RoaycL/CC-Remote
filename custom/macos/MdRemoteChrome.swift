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

    private struct DisplayTab: Equatable {
        let index: Int
        let label: String

        init?(_ row: [String: Any]) {
            guard let index = row["index"] as? Int, let label = row["label"] as? String else {
                return nil
            }
            self.index = index
            self.label = label
        }
    }

    // UU Mac title bar (measured 1:1 against its 40 pt bar): #DFE2E5; the
    // selected display tab is a white 230×34 body 6 pt below the top with
    // 8 pt top corners and 6 pt flares into the bar at the bottom; the others
    // are #C3C8CD 28 pt pills 6 pt from top and bottom. Icon (9 pt in) and
    // label (34 pt in) sit on the bar's centre line, level with the device
    // name, in both states.
    static let barColor = MdPalette.color(0xDFE2E5, 0x28292C)
    static let tabColor = MdPalette.color(0xFFFFFF, 0x3A3B3F)
    static let pillColor = MdPalette.color(0xC3C8CD, 0x46474B)
    static let pillLabel = MdPalette.color(0x5A5D60, 0xB4B6BA)
    private static let tabBody: CGFloat = 230
    private static let flare: CGFloat = 6

    // An NSButton, like the shield and device name that do respond in this bar;
    // the plain-NSView version did not switch displays when pressed.
    private final class DisplayTabView: NSButton {
        let icon = NSImageView()
        let label = NSTextField(labelWithString: "")
        var onPress: (() -> Void)?
        var selected = false {
            didSet { if selected != oldValue { refresh() } }
        }
        private var hovering = false {
            didSet { if hovering != oldValue { needsDisplay = true } }
        }

        override init(frame: NSRect) {
            super.init(frame: frame)
            translatesAutoresizingMaskIntoConstraints = false
            isBordered = false
            title = ""
            imagePosition = .noImage
            setButtonType(.momentaryChange)
            target = self
            action = #selector(pressed)
            icon.image = NSImage(systemSymbolName: "display", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
            label.font = .systemFont(ofSize: 12)
            label.lineBreakMode = .byTruncatingTail
            label.cell?.truncatesLastVisibleLine = true
            for view in [icon, label] as [NSView] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
            }
            let inset = MdRemoteChrome.flare
            NSLayoutConstraint.activate([
                widthAnchor.constraint(equalToConstant: MdRemoteChrome.tabBody + inset * 2),
                heightAnchor.constraint(equalToConstant: 34),
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset + 9),
                icon.widthAnchor.constraint(equalToConstant: 15),
                // The bar's centre is 20 pt down; this 34 pt view starts 6 pt
                // down, so its centre line is 3 pt below the bar's.
                icon.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -3),
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset + 34),
                label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor,
                                                constant: -(inset + 9)),
                label.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -3),
            ])
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited,
                                                                  .activeInActiveApp, .inVisibleRect],
                                           owner: self))
            refresh()
        }

        required init?(coder: NSCoder) { return nil }

        func update(_ tab: DisplayTab) {
            if label.stringValue != tab.label {
                label.stringValue = tab.label
                toolTip = tab.label
                setAccessibilityLabel(tab.label)
            }
        }

        private func refresh() {
            label.textColor = selected ? .labelColor : MdRemoteChrome.pillLabel
            icon.contentTintColor = selected ? .labelColor : MdRemoteChrome.pillLabel
            setAccessibilityRole(.radioButton)
            setAccessibilityValue(selected)
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            let f = MdRemoteChrome.flare, r: CGFloat = 8
            let body = bounds.insetBy(dx: f, dy: 0)
            if selected {
                // Flipped-agnostic: y = 0 is the bar's bottom edge here.
                let path = NSBezierPath()
                path.move(to: NSPoint(x: bounds.minX, y: bounds.minY))
                path.appendArc(withCenter: NSPoint(x: bounds.minX, y: bounds.minY + f),
                               radius: f, startAngle: 270, endAngle: 360)
                path.line(to: NSPoint(x: body.minX, y: body.maxY - r))
                path.appendArc(withCenter: NSPoint(x: body.minX + r, y: body.maxY - r),
                               radius: r, startAngle: 180, endAngle: 90, clockwise: true)
                path.line(to: NSPoint(x: body.maxX - r, y: body.maxY))
                path.appendArc(withCenter: NSPoint(x: body.maxX - r, y: body.maxY - r),
                               radius: r, startAngle: 90, endAngle: 0, clockwise: true)
                path.line(to: NSPoint(x: body.maxX, y: bounds.minY + f))
                path.appendArc(withCenter: NSPoint(x: bounds.maxX, y: bounds.minY + f),
                               radius: f, startAngle: 180, endAngle: 270)
                path.close()
                MdRemoteChrome.tabColor.setFill()
                path.fill()
            } else {
                // y = 0 is the bar's bottom: the pill spans 6…34.
                let pill = NSRect(x: body.minX, y: 6, width: body.width, height: 28)
                let shape = NSBezierPath(roundedRect: pill, xRadius: 6, yRadius: 6)
                MdRemoteChrome.pillColor.setFill()
                shape.fill()
                if hovering {
                    NSColor.black.withAlphaComponent(0.06).setFill()
                    shape.fill()
                }
            }
        }

        override func mouseEntered(with event: NSEvent) { hovering = true }
        override func mouseExited(with event: NSEvent) { hovering = false }
        // The tabs sit in the title bar, where a plain view (and its icon and
        // label) lets the press drag the window and the click never arrives.
        override var mouseDownCanMoveWindow: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? {
            frame.contains(point) ? self : nil  // `point` is in the superview's coordinates
        }
        @objc private func pressed() { onPress?() }
        override var acceptsFirstResponder: Bool { false }
    }

    /// UU's connection-quality bars: green / orange / red by delay.
    private static func signalBars(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 11, height: 10), flipped: false) { _ in
            color.setFill()
            for (i, h) in [4.0, 7.0, 10.0].enumerated() {
                NSBezierPath(roundedRect: NSRect(x: Double(i) * 4, y: 0, width: 2.4, height: h),
                             xRadius: 1, yRadius: 1).fill()
            }
            return true
        }
    }

    private let background = NSView()
    private let device = MdRemoteChromeButton(symbol: nil)
    private let shield = MdRemoteChromeButton(symbol: nil)
    private let separator = NSView()
    private let plus = MdRemoteChromeButton(symbol: "plus", size: 13)
    private let control = MdRemoteChromeButton(symbol: "switch.2", size: 13)
    private var displayRows: [DisplayTab] = []
    private var displayViews: [DisplayTabView] = []
    private var currentDisplay: Int?
    private var connectedAt: Date?
    private var clock: Timer?
    private var signalColor = NSColor.secondaryLabelColor
    private lazy var stripWidth: NSLayoutConstraint = {
        let c = strip.widthAnchor.constraint(equalToConstant: 0)
        c.priority = .defaultHigh
        return c
    }()

    private weak var flutterResponder: NSView?
    private let channel: FlutterMethodChannel
    private let releaseRelativeCapture: () -> Void
    private let strip = MdRemoteTabScrollView()
    private let tabs = NSStackView()
    private let info = MdRemoteChromeButton(symbol: nil)
    private var panelsEnabled = false
    private var panel: MdRemotePanel?
    private var security: MdSecurityPanel?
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
        bar.security?.close()
        bar.pending = nil
        bar.channel.setMethodCallHandler(nil)
        bar.observers.forEach { NotificationCenter.default.removeObserver($0) }
        bar.observers.removeAll()
        bar.clock?.invalidate()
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
        material = .titlebar
        state = .inactive
        blendingMode = .withinWindow
        translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(self, positioned: .above, relativeTo: nil)
        background.wantsLayer = true
        background.translatesAutoresizingMaskIntoConstraints = false
        addSubview(background)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 0
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            leading, topAnchor.constraint(equalTo: root.topAnchor),
            leadingAnchor.constraint(equalTo: root.leadingAnchor),
            trailingAnchor.constraint(equalTo: root.trailingAnchor),
            heightAnchor.constraint(equalToConstant: height),
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            strip.heightAnchor.constraint(equalToConstant: height),
        ])
        updateColors()

        // Device name (UU: 13 pt) and the encrypted-session shield.
        device.font = .systemFont(ofSize: 13, weight: .medium)
        device.contentTintColor = .secondaryLabelColor
        device.onPress = { [weak self] anchor in
            guard let self = self, let id = self.selected else { return }
            self.perform("sessions", sessionID: id, anchor: anchor)
        }
        device.onContext = { [weak self] anchor in
            guard let self = self, let id = self.selected else { return }
            self.perform("tabMenu", sessionID: id, anchor: anchor)
        }
        row.addArrangedSubview(device)
        row.setCustomSpacing(14, after: device)
        if #available(macOS 12, *) {
            shield.image = NSImage(systemSymbolName: "bolt.shield", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
                    .applying(.init(paletteColors: [.secondaryLabelColor, .systemOrange])))
        } else {
            shield.image = NSImage(systemSymbolName: "bolt.shield", accessibilityDescription: nil)
            shield.contentTintColor = .secondaryLabelColor
        }
        shield.imagePosition = .imageOnly
        // UU Mac: the shield opens 安全状态 (防窥模式, 自动锁屏).
        shield.onPress = { [weak self] anchor in
            guard let self = self, self.security == nil, let id = self.selected else { return }
            self.perform("security", sessionID: id, anchor: anchor)
        }
        row.addArrangedSubview(shield)
        row.setCustomSpacing(13 - Self.flare, after: shield)

        // Display tabs: the body's flares overlap the 6 pt gap between bodies.
        tabs.orientation = .horizontal
        tabs.alignment = .bottom
        tabs.spacing = 6 - Self.flare * 2
        strip.drawsBackground = false
        strip.hasHorizontalScroller = true
        strip.autohidesScrollers = true
        strip.scrollerStyle = .overlay
        strip.documentView = tabs
        row.addArrangedSubview(strip)
        row.setCustomSpacing(3 - Self.flare, after: strip)

        separator.wantsLayer = true
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.widthAnchor.constraint(equalToConstant: 1).isActive = true
        separator.heightAnchor.constraint(equalToConstant: 14).isActive = true
        row.addArrangedSubview(separator)
        row.setCustomSpacing(5, after: separator)

        plus.contentTintColor = .secondaryLabelColor
        row.addArrangedSubview(plus)
        plus.widthAnchor.constraint(equalToConstant: 24).isActive = true
        plus.heightAnchor.constraint(equalToConstant: 24).isActive = true
        row.setCustomSpacing(13, after: plus)
        buttons["plus"] = plus

        // Signal bars and the session clock; a panel button when panels are on.
        info.isEnabled = false
        info.onPress = { [weak self] anchor in
            guard let self = self, self.panelsEnabled, let id = self.selected else { return }
            self.perform("info", sessionID: id, anchor: anchor)
        }
        row.addArrangedSubview(info)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        row.addArrangedSubview(spacer)

        control.font = .systemFont(ofSize: 12)
        control.imagePosition = .imageLeading
        control.imageHugsTitle = true
        control.contentTintColor = .secondaryLabelColor
        row.addArrangedSubview(control)
        buttons["controlCenter"] = control

        for (action, button) in [("plus", plus), ("controlCenter", control)] {
            button.isEnabled = false
            button.onPress = { [weak self] anchor in
                guard let self = self, let id = self.selected else { return }
                self.perform(action, sessionID: id, anchor: anchor)
            }
        }
        strip.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        stripWidth.isActive = true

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
            case "security":
                self.showSecurity(args, result: result)
            case "securityUpdate":
                if args["sessionID"] as? String == self.pending?.sessionID {
                    self.security?.update(args)
                }
                result(nil)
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
                    self.security?.close()
                case NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification:
                    self.publishFocus(false)
                    self.trackedMenu?.cancelTracking()
                    self.panel?.close()
                    self.security?.close()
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
        clock?.invalidate()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            background.layer?.backgroundColor = Self.barColor.cgColor
            separator.layer?.backgroundColor = MdPalette.color(0x8A8C8E, 0x5A5C60).cgColor
        }
        displayViews.forEach { $0.needsDisplay = true }
        renderStatus()
    }

    private func updateLeadingInset() {
        guard let window = window else { return }
        let inset: CGFloat
        if window.styleMask.contains(.fullScreen) {
            inset = 8
        } else if #available(macOS 26, *),
                  let zoom = window.standardWindowButton(.zoomButton), !zoom.isHidden {
            inset = max(92, convert(zoom.convert(zoom.bounds, to: nil), from: nil).maxX + 24)
        } else {
            inset = 92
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
        if rows != nextRows || selected != nextSelected {
            let switched = selected != nextSelected
            rows = nextRows
            selected = nextSelected
            if switched {
                trackedMenu?.cancelTracking()
                panel?.close()
                security?.close()
            }
            if switched { restoreCanvas() }
        }
        let name = rows.first(where: { $0.id == selected }).map { tab in
            tab.unread > 0 ? "\(tab.name) (\(tab.unread))" : tab.name
        } ?? ""
        if device.title != name {
            device.title = name
            device.toolTip = name
            device.setAccessibilityLabel(name)
        }
        if shield.toolTip != labels["secure"] { shield.toolTip = labels["secure"] }
        if control.title != labels["controlCenter"] ?? "" {
            control.title = labels["controlCenter"] ?? ""
        }
        let nextDisplays = (args["displays"] as? [[String: Any]] ?? []).compactMap(DisplayTab.init)
        let nextCurrent = args["currentDisplay"] as? Int
        if nextDisplays != displayRows || nextCurrent != currentDisplay {
            displayRows = nextDisplays
            currentDisplay = nextCurrent
            updateDisplayTabs()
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
        if !ready { security?.close() }
        if panelsEnabled, !ready || (pending != nil && pending?.sessionID != selected) {
            panel?.close()
            if let window = window { _ = MdFormSheet.dismissRemoteForm(in: window) }
        }
        info.isEnabled = selected != nil && ready
        info.toolTip = args["status"] as? String
        info.setAccessibilityLabel(labels["info"] ?? info.toolTip)

        let delay = args["delay"] as? Int
        switch delay {
        case let value? where value <= 120: signalColor = MdPalette.color(0x34C759, 0x34C759)
        case let value? where value <= 250: signalColor = MdPalette.color(0xE57C00, 0xE57C00)
        case .some: signalColor = MdPalette.color(0xED293A, 0xED293A)
        case .none: signalColor = .tertiaryLabelColor
        }
        let since = (args["connectedAt"] as? NSNumber).map {
            Date(timeIntervalSince1970: $0.doubleValue / 1000)
        }
        if since != connectedAt {
            connectedAt = since
            clock?.invalidate()
            clock = nil
            if since != nil {
                let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                    self?.renderStatus()
                }
                RunLoop.main.add(timer, forMode: .common)
                clock = timer
            }
        }
        renderStatus()
    }

    /// Signal bars and the session clock (UU: 00:00:12, 11 pt, monospaced).
    private func renderStatus() {
        let text = NSMutableAttributedString()
        let bars = NSTextAttachment()
        bars.image = Self.signalBars(signalColor)
        bars.bounds = NSRect(x: 0, y: 0, width: 11, height: 10)
        text.append(NSAttributedString(attachment: bars))
        if let since = connectedAt {
            let seconds = max(0, Int(Date().timeIntervalSince(since)))
            let clock = String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60,
                               seconds % 60)
            text.append(NSAttributedString(string: "   " + clock, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.secondaryLabelColor,
                .baselineOffset: 0.5,
            ]))
        }
        if info.attributedTitle != text { info.attributedTitle = text }
    }

    private func enablePanels() -> Bool {
        panelsEnabled = true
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

    private func showSecurity(_ args: [String: Any], result: @escaping FlutterResult) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.closing, let window = self.window,
                  window.isKeyWindow, !self.sheetBeginning, window.attachedSheet == nil,
                  self.security == nil, let id = args["sessionID"] as? String,
                  let pending = self.pending, pending.sessionID == id, self.selected == id,
                  pending.anchor.window === window
            else { result(nil); return }
            let panel = MdSecurityPanel(args, act: { [weak self] row, value in
                self?.channel.invokeMethod("securityAction",
                                           arguments: ["sessionID": id, "id": row, "value": value])
            }, done: { [weak self] in
                self?.security = nil
                result(nil)
            })
            self.security = panel
            panel.show(below: pending.anchor)
        }
    }

    private func updateDisplayTabs() {
        while displayViews.count > displayRows.count {
            let view = displayViews.removeLast()
            tabs.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        while displayViews.count < displayRows.count {
            let view = DisplayTabView(frame: .zero)
            let slot = displayViews.count
            view.onPress = { [weak self] in
                guard let self = self, let id = self.selected,
                      self.displayRows.indices.contains(slot) else { return }
                let index = self.displayRows[slot].index
                guard index != self.currentDisplay else { return }
                self.perform("display:\(index)", sessionID: id, anchor: view)
            }
            displayViews.append(view)
            tabs.addArrangedSubview(view)
        }
        for (view, row) in zip(displayViews, displayRows) {
            view.update(row)
            view.selected = row.index == currentDisplay
        }
        let size = NSSize(width: tabs.fittingSize.width, height: strip.frame.height > 0
                          ? strip.frame.height : bounds.height)
        if tabs.frame.size != size { tabs.frame.size = size }
        if stripWidth.constant != size.width { stripWidth.constant = size.width }
        tabs.layoutSubtreeIfNeeded()
        if let view = displayViews.first(where: \.selected) { view.scrollToVisible(view.bounds) }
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
