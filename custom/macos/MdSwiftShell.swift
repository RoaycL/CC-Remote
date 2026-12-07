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
