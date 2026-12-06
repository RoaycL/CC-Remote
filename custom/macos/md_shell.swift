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

    private func rebuild() {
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
    var hoverColor: NSColor? = NSColor(md: 0xF5F5F5)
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
        layer?.backgroundColor = (hot ? hoverColor! : NSColor(md: 0xFBFBFB)).cgColor
    }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        if event.clickCount == 2, let double = onDoubleClick {
            double()
        } else if event.clickCount == 1 {
            onClick?()
        }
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
