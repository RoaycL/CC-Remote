import SwiftUI

@available(macOS 11, *)
private final class MdSwiftShellSidebar: MdDimmable, MdShellSidebarPart {
    weak var shell: MdShellController?
    private let scroll = NSScrollView()
    private let list = MdFlippedView()
    private lazy var hosting = MdSwiftSidebarListHost(rootView: sidebarList([]))
    private var cards: [MdCard] = []
    private var decorations = NSDictionary()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        paletteBackground = MdShellStyle.sidebarBg
        if #available(macOS 13, *) { hosting.sizingOptions = [] }
        list.addSubview(hosting)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = list
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(_ state: [String: Any]) {
        let next = ["banner": state["banner"] ?? 0, "notice": state["notice"] ?? 0]
        if !decorations.isEqual(to: next) {
            decorations = NSDictionary(dictionary: next)
            cards.forEach { $0.removeFromSuperview() }
            cards = []
            if let banner = state["banner"] as? [String: Any] {
                cards.append(MdBannerCard(banner) { [weak self] in self?.shell?.send("banner") })
            }
            if let notice = state["notice"] as? [String: Any] {
                cards.append(MdNoticeCard(notice) { [weak self] id in self?.shell?.send("notice", id) })
            }
            cards.forEach(addSubview)
            needsLayout = true
        }
        let sections = state["sections"] as? [[String: Any]] ?? []
        if !NSArray(array: hosting.rootView.sections).isEqual(to: sections) {
            hosting.rootView = sidebarList(sections)
            needsLayout = true
        }
    }

    private func sidebarList(_ sections: [[String: Any]]) -> MdSwiftSidebarList {
        MdSwiftSidebarList(sections: sections) { [weak self] event, id in self?.shell?.send(event, id) }
    }

    override func layout() {
        super.layout()
        var y = MdShellStyle.barHeight
        let width = MdShellStyle.sidebarWidth - 20
        for card in cards {
            card.frame = NSRect(x: 10, y: y + 4, width: width, height: card.height(for: width))
            y = card.frame.maxY + 4
        }
        scroll.frame = NSRect(x: 0, y: y, width: bounds.width, height: max(0, bounds.height - y))
        list.frame = NSRect(x: 0, y: 0, width: MdShellStyle.sidebarWidth,
                            height: CGFloat(hosting.rootView.rows.count) * 36 + 16)
        hosting.frame = list.bounds
    }
}

@available(macOS 11, *)
private final class MdSwiftSidebarListHost: NSHostingView<MdSwiftSidebarList> {
    override var acceptsFirstResponder: Bool { false }
}

@available(macOS 11, *)
private struct MdSwiftSidebarList: View {
    let sections: [[String: Any]]
    let rows: [Row]
    let send: (String, String) -> Void

    struct Row: Identifiable {
        let event: String
        let values: [String: Any]
        var key: String { values["id"] as? String ?? "" }
        var id: String { "\(event):\(key)" }
    }

    init(sections: [[String: Any]], send: @escaping (String, String) -> Void) {
        self.sections = sections
        self.send = send
        rows = sections.flatMap { section in
            let header = Row(event: "toggle", values: section)
            guard section["open"] as? Bool != false else { return [header] }
            let items = section["items"] as? [[String: Any]] ?? []
            return [header] + items.map { Row(event: "nav", values: $0) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(rows) { row in
                MdSwiftSidebarRow(row: row) { send(row.event, row.key) }
            }
            Color.clear.frame(height: 16)
        }
        .frame(width: MdShellStyle.sidebarWidth)
        .ignoresSafeArea()
    }
}

@available(macOS 11, *)
private struct MdSwiftSidebarRow: View {
    let row: MdSwiftSidebarList.Row
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        if row.event == "toggle" {
            header
        } else {
            item
        }
    }

    private var header: some View {
        let values = row.values
        let open = values["open"] as? Bool != false
        return ZStack(alignment: .topLeading) {
            mdSwiftShellGlyph(MdShellStyle.symbol(values["symbol"] as? String ?? "square", 15,
                                                   fallback: values["fallback"] as? String), MdShellStyle.text)
                .frame(width: 20, height: 20).offset(x: 15, y: 8)
            mdSwiftLabel(values["title"] as? String ?? "", 14, weight: .medium)
                .frame(width: 163, height: 19, alignment: .leading).offset(x: 42, y: 8)
            mdSwiftShellGlyph(MdShellStyle.symbol(open ? "chevron.up" : "chevron.down", 10, weight: .semibold),
                              MdShellStyle.text)
                .frame(width: 14, height: 14).offset(x: 211, y: 11)
        }
        .frame(width: MdShellStyle.sidebarWidth, height: 36, alignment: .topLeading)
        .overlay(MdSwiftControl(make: { MdHotView(frame: .zero) }, click: { _ in action() }))
    }

    private var item: some View {
        let values = row.values
        let kind = values["kind"] as? String ?? "device"
        let online = values["online"] as? Bool == true
        let dimmed = values["dim"] as? Bool == true
        let selected = values["selected"] as? Bool == true
        let background = selected ? MdShellStyle.selected : (hovering ? MdShellStyle.hover : .clear)
        let count = values["badge"] as? Int ?? 0
        let glyph = MdShellStyle.symbol("rectangle.on.rectangle", 9, weight: .semibold)
        let badgeWidth = count > 0
            ? mdSwiftLabelWidth("\(count)", size: 11, weight: .semibold) + (glyph?.size.width ?? 0) + 13
            : 0
        let badge = NSRect(x: 224 - badgeWidth, y: 9, width: badgeWidth, height: 18)
        let label = NSRect(x: 70, y: 8, width: max(0, badge.minX - (count > 0 ? 6 : 0) - 70), height: 20)
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 6).fill(Color(background))
                .frame(width: 224, height: 34).offset(x: 8, y: 1)
            if kind == "device", online {
                Circle().fill(Color(MdShellStyle.online)).frame(width: 6, height: 6).offset(x: 29, y: 15)
            }
            itemGlyph(kind: kind, online: online).frame(width: 22, height: 22).offset(x: 42, y: 7)
            mdSwiftLabel(values["label"] as? String ?? "", 14, dimmed ? MdShellStyle.textMuted : MdShellStyle.text,
                         weight: dimmed ? .regular : .medium)
                .frame(width: label.width, height: label.height, alignment: .leading)
                .offset(x: label.minX, y: label.minY)
            if count > 0 {
                HStack(spacing: 3) {
                    mdSwiftShellGlyph(glyph, MdPalette.accentText)
                    mdSwiftLabel("\(count)", 11, MdPalette.accentText, weight: .semibold).fixedSize()
                }
                .frame(width: badge.width, height: badge.height)
                .background(Capsule().fill(Color(MdShellStyle.accentSoft)))
                .offset(x: badge.minX, y: badge.minY)
            }
        }
        .frame(width: MdShellStyle.sidebarWidth, height: 36, alignment: .topLeading)
        .overlay(MdSwiftSidebarPointer(label: label, labelTip: values["tooltip"] as? String,
                                       badge: badge, badgeTip: count > 0 ? values["badgeTooltip"] as? String : nil,
                                       hover: { hovering = $0 }, action: action))
    }

    @ViewBuilder
    private func itemGlyph(kind: String, online: Bool) -> some View {
        if kind == "grid" {
            mdSwiftShellGlyph(MdShellStyle.symbol("square.grid.2x2.fill", 17), MdPalette.accentText)
        } else {
            let fill = kind == "device" && !online ? MdShellStyle.offlineTile : MdShellStyle.accent
            let glyph = MdShellStyle.symbol(row.values["symbol"] as? String ?? "desktopcomputer", 11,
                                            weight: .semibold, fallback: row.values["fallback"] as? String)
            mdSwiftShellGlyph(glyph, .white)
                .frame(width: 20, height: 20)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color(fill)))
        }
    }
}

@available(macOS 11, *)
private struct MdSwiftSidebarPointer: NSViewRepresentable {
    let label: NSRect
    let labelTip: String?
    let badge: NSRect
    let badgeTip: String?
    let hover: (Bool) -> Void
    let action: () -> Void

    func makeNSView(context: Context) -> MdHotView {
        let view = MdHotView(frame: .zero)
        view.addSubview(NSView(frame: .zero))
        view.addSubview(NSView(frame: .zero))
        return view
    }

    func updateNSView(_ view: MdHotView, context: Context) {
        let needsCursor = view.onClick == nil
        view.onClick = action
        view.onHover = hover
        for (region, (rect, tip)) in zip(view.subviews, [(label, labelTip), (badge, badgeTip)]) {
            region.frame = rect
            if region.toolTip != tip { region.toolTip = tip }
        }
        if needsCursor { view.window?.invalidateCursorRects(for: view) }
    }
}

@available(macOS 11, *)
@ViewBuilder
private func mdSwiftShellGlyph(_ image: NSImage?, _ color: NSColor) -> some View {
    if let image = image {
        Image(nsImage: image).renderingMode(.template).foregroundColor(Color(color))
    }
}

@available(macOS 11, *)
private final class MdSwiftShellBar: MdDimmable, MdShellBarPart {
    weak var shell: MdShellController?
    private let heading = MdSwiftBarHeadingHost(rootView: MdSwiftBarHeading([:]))
    private let more = NSButton()
    private var peerMenu: [[String: Any]]?
    private let cluster = MdToolCluster()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        paletteBackground = MdPalette.surface
        more.bezelStyle = .recessed
        more.showsBorderOnlyWhileMouseInside = true
        more.imagePosition = .imageOnly
        more.image = MdShellBar.vertical(MdShellStyle.symbol("ellipsis", 14, weight: .bold))
        more.contentTintColor = MdShellStyle.textSecondary
        more.target = self
        more.action = #selector(openPeerMenu)
        if #available(macOS 13, *) { heading.sizingOptions = [] }
        [heading, more, cluster].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(_ bar: [String: Any], tools: [[String: Any]]) {
        let next = MdSwiftBarHeading(bar)
        let headingChanged = heading.rootView != next
        if headingChanged { heading.rootView = next }
        peerMenu = bar["peerMenu"] as? [[String: Any]]
        let hideMore = peerMenu == nil
        let visibilityChanged = more.isHidden != hideMore
        if visibilityChanged { more.isHidden = hideMore }
        let tooltip = bar["peerMenuTooltip"] as? String
        if more.toolTip != tooltip { more.toolTip = tooltip }
        cluster.shell = shell
        let width = cluster.fittingSize.width
        cluster.set(tools)
        if headingChanged || visibilityChanged || width != cluster.fittingSize.width { needsLayout = true }
    }

    override func layout() {
        super.layout()
        let clusterWidth = cluster.fittingSize.width
        cluster.frame = NSRect(x: bounds.width - 7 - clusterWidth, y: 7, width: clusterWidth, height: 38)
        let content = heading.rootView
        let x = content.titleX
        let maxTitle = cluster.frame.minX - 16 - x - (more.isHidden ? 0 : 34)
        let end = x + min(content.titleWidth, max(0, maxTitle))
        heading.frame = NSRect(x: 0, y: 0, width: end, height: bounds.height)
        more.frame = NSRect(x: end + 4, y: 13, width: 26, height: 26)
    }

    @objc private func openPeerMenu() {
        guard let items = peerMenu, shell?.blocked == false else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.shell?.blocked == false, self.more.window != nil,
                  !self.more.isHiddenOrHasHiddenAncestor,
                  let chosen = MdNativeMenu.popUp(items, below: self.more, alignLeft: true) else { return }
            self.shell?.send("peerMenu", nil, chosen)
        }
    }
}

@available(macOS 11, *)
private final class MdSwiftBarHeadingHost: NSHostingView<MdSwiftBarHeading> {
    // The title and pill are part of the draggable title bar.
    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@available(macOS 11, *)
private struct MdSwiftBarHeading: View, Equatable {
    let title: String
    let status: String?
    let statusText: String
    let dimmed: Bool

    init(_ bar: [String: Any]) {
        title = bar["title"] as? String ?? ""
        status = bar["status"] as? String
        statusText = bar["statusText"] as? String ?? ""
        dimmed = bar["dim"] as? Bool == true
    }

    private var online: Bool { status == "online" }
    private var pillWidth: CGFloat {
        mdSwiftLabelWidth(statusText, size: 12, weight: .medium) + (online ? 30 : 26)
    }
    var titleX: CGFloat { status == nil ? 32 : 47 + pillWidth }
    var titleWidth: CGFloat { mdSwiftLabelWidth(title, size: 16, weight: .semibold) }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                if status != nil {
                    pill.offset(x: 36, y: 16)
                }
                mdSwiftLabel(title, 16, dimmed ? MdShellStyle.textSecondary : MdShellStyle.text, weight: .semibold)
                    .frame(width: max(0, geometry.size.width - titleX), height: 21, alignment: .leading)
                    .offset(x: titleX, y: 15)
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .ignoresSafeArea()
    }

    private var pill: some View {
        let width = pillWidth
        let left: CGFloat = online ? 20 : 13
        return ZStack(alignment: .topLeading) {
            Capsule().fill(Color(online ? MdPalette.statusOn : NSColor(md: 0xEAEAEA)))
            if online {
                Circle().fill(Color(MdShellStyle.online)).frame(width: 6, height: 6).offset(x: 10, y: 7)
            }
            mdSwiftLabel(statusText, 12, online ? .white : MdShellStyle.textMuted, weight: .medium)
                .frame(width: width - left - 10, height: 20, alignment: .leading).offset(x: left)
        }
        .frame(width: width, height: 20)
    }
}
