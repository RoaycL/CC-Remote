import SwiftUI

@available(macOS 11, *)
private enum MdDeviceGridStyle {
    static let background = MdPalette.color(0xF3F4F1, 0x242429)
    static let ink = MdPalette.color(0x1C2320, 0xECEFEB)
    static let muted = MdPalette.color(0x5C6660, 0xB3BDB6)
    static let border = MdPalette.color(0xDADDD7, 0x505650)
    static let cardBorder = MdPalette.color(0xE2E5E0, 0x474C49)
    static let surface = MdPalette.color(0xFFFFFF, 0x303432)
    static let track = MdPalette.color(0xE6E8E3, 0x383D39)
    static let mint = MdPalette.color(0xDDF0E7, 0x293D34)
    static let deepGreen = MdPalette.color(0x0E5F43, 0x9AD9BC)
    static let green = MdPalette.color(0x16825D, 0x6DCE9D)
    static let offline = MdPalette.color(0xB5BBB5, 0x77827D)
    static let dashed = MdPalette.color(0xC4C9C2, 0x616A64)

    static var cardBackground: some View {
        RoundedRectangle(cornerRadius: 16).fill(Color(surface))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color(cardBorder)))
    }
}

@available(macOS 11, *)
private enum MdHomeStyle {
    static let background = MdPalette.color(0xF3F4F1, 0x141816)
    static let surface = MdPalette.color(0xFFFFFF, 0x1D2220)
    static let border = MdPalette.color(0xDADDD7, 0x343B37)
    static let cardBorder = MdPalette.color(0xE2E5E0, 0x2C3330)
    static let divider = MdPalette.color(0xEEF0EC, 0x262C29)
    static let track = MdPalette.color(0xE6E8E3, 0x2A302D)
    static let ink = MdPalette.color(0x1C2320, 0xE9EDEA)
    static let secondary = MdPalette.color(0x5C6660, 0xA7B0AB)
    static let muted = MdPalette.color(0x8A938D, 0x7A847E)
    static let green = MdPalette.color(0x16825D, 0x2FA678)
    static let mint = MdPalette.color(0xDDF0E7, 0x173A2C)
    static let deepGreen = MdPalette.color(0x0E5F43, 0x6FD3A6)
    static let credentialLabel = MdPalette.rgb(0x3E5A4D)
    static let offline = MdPalette.color(0xB5BBB5, 0x59625D)
    static let dashed = MdPalette.color(0xC4C9C2, 0x4A524E)
    static let danger = MdPalette.color(0xC2412D, 0xF07A66)
    static let dangerBackground = MdPalette.color(0xFBE4DF, 0x3D211C)

    static var cardBackground: some View {
        RoundedRectangle(cornerRadius: 16).fill(Color(surface))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color(cardBorder)))
    }
}

private enum MdDeviceGridLanguage {
    case simplified, traditional, english

    init(_ title: String) {
        switch title {
        case "我的设备": self = .simplified
        case "我的裝置": self = .traditional
        default: self = .english
        }
    }

    func text(_ simplified: String, _ traditional: String, _ english: String) -> String {
        switch self {
        case .simplified: return simplified
        case .traditional: return traditional
        case .english: return english
        }
    }
}

@available(macOS 11, *)
@ViewBuilder
private func mdDeviceGridMenu<Content: View>(_ menu: Content) -> some View {
    if #available(macOS 12, *) {
        menu.menuStyle(BorderlessButtonMenuStyle()).menuIndicator(.hidden)
    } else {
        menu.menuStyle(BorderlessButtonMenuStyle())
    }
}

@available(macOS 11, *)
private func mdHomeIDField(_ hint: String, text: Binding<String>, usesHomePalette: Bool = true,
                           onCommit: @escaping () -> Void) -> some View {
    ZStack(alignment: .leading) {
        if usesHomePalette && text.wrappedValue.isEmpty {
            Text(hint).foregroundColor(Color(MdHomeStyle.muted)).lineLimit(1)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        TextField(usesHomePalette ? "" : hint, text: text, onCommit: onCommit)
            .textFieldStyle(PlainTextFieldStyle())
            .foregroundColor(Color(usesHomePalette ? MdHomeStyle.ink : MdDeviceGridStyle.ink))
    }
}

@available(macOS 11, *)
private final class MdSwiftDevicesHeader: MdDimmable {
    static let barHeight: CGFloat = 64
    weak var shell: MdShellController?
    private lazy var hosting = NSHostingView(rootView: header([:]))
    private var controls = NSDictionary()
    private var decorations = NSDictionary()
    private var cards: [MdCard] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        paletteBackground = MdDeviceGridStyle.background
        if #available(macOS 13, *) { hosting.sizingOptions = [] }
        addSubview(hosting)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    static func title(_ state: [String: Any]) -> String? {
        let sections = state["sections"] as? [[String: Any]]
        return sections?.first(where: { $0["id"] as? String == "devices" })?["title"] as? String
    }

    static func accountAction(_ tools: [[String: Any]]) -> (id: String, value: Int?)? {
        if tools.contains(where: { $0["id"] as? String == "login" }) { return ("login", nil) }
        if tools.contains(where: { tool in
            guard tool["id"] as? String == "account", let menu = tool["menu"] as? [[String: Any]] else { return false }
            return menu.contains { $0["id"] as? Int == 1 && $0["enabled"] as? Bool != false }
        }) { return ("account", 1) }
        return nil
    }

    func showAccount() {
        guard let actions = controls["tools"] as? [[String: Any]], let account = Self.accountAction(actions) else { return }
        shell?.runDeviceGridTool(account.id, account.value, revision: controls["revision"] as? Int)
    }

    func update(_ state: [String: Any], selected: String) {
        let next: [String: Any] = [
            "title": Self.title(state) ?? "", "brand": state["windowTitle"] as? String ?? "CC远程",
            "tools": state["tools"] as? [[String: Any]] ?? [],
            "revision": (state["bar"] as? [String: Any])?["nativeCoreRevision"] ?? NSNull(),
            "selected": selected,
            "portForwardAvailable": state["portForwardAvailable"] as? Bool == true,
        ]
        if !controls.isEqual(to: next) {
            controls = NSDictionary(dictionary: next)
            paletteBackground = MdHomeStyle.background
            hosting.rootView = header(next)
        }
        let nextDecorations = ["banner": state["banner"] ?? 0, "notice": state["notice"] ?? 0]
        if !decorations.isEqual(to: nextDecorations) {
            decorations = NSDictionary(dictionary: nextDecorations)
            cards.forEach { $0.removeFromSuperview() }
            cards = []
            if let banner = state["banner"] as? [String: Any] {
                cards.append(MdBannerCard(banner) { [weak self] in self?.shell?.sendPresentation(.incoming, from: banner, "banner") })
            }
            if let notice = state["notice"] as? [String: Any] {
                cards.append(MdNoticeCard(notice) { [weak self] id in self?.shell?.sendPresentation(.notice, from: notice, id) })
            }
            cards.forEach(addSubview)
            needsLayout = true
        }
    }

    func height(for width: CGFloat) -> CGFloat {
        cards.reduce(Self.barHeight) { $0 + $1.height(for: cardWidth(width)) + 8 }
    }

    override func layout() {
        super.layout()
        hosting.frame = NSRect(x: 0, y: 0, width: bounds.width, height: Self.barHeight)
        let width = cardWidth(bounds.width)
        var y = Self.barHeight
        for card in cards {
            card.frame = NSRect(x: 40, y: y + 4, width: width, height: card.height(for: width))
            y = card.frame.maxY + 4
        }
    }

    private func cardWidth(_ width: CGFloat) -> CGFloat { max(40, min(width - 80, 640)) }

    private func header(_ values: [String: Any]) -> MdSwiftDevicesHeaderBar {
        let revision = values["revision"] as? Int
        return MdSwiftDevicesHeaderBar(title: values["title"] as? String ?? "", brand: values["brand"] as? String ?? "",
                                       tools: values["tools"] as? [[String: Any]] ?? [],
                                       selected: values["selected"] as? String ?? "",
                                       portForwardAvailable: values["portForwardAvailable"] as? Bool == true,
                                       navigate: { [weak self] id in
            self?.shell?.navigateHomeTab(id)
        }, connect: { [weak self] id in
            self?.shell?.requestDeviceAssistConnect(id)
        }, tool: { [weak self] id, value in
            guard let self = self, !self.isHidden else { return }
            self.shell?.runDeviceGridTool(id, value, revision: revision)
        })
    }
}

@available(macOS 11, *)
private struct MdSwiftDevicesHeaderBar: View {
    let title: String
    let brand: String
    let tools: [[String: Any]]
    let selected: String
    let portForwardAvailable: Bool
    let navigate: (String) -> Void
    let connect: (String) -> Void
    let tool: (String, Int?) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var deviceID = ""
    private var language: MdDeviceGridLanguage { MdDeviceGridLanguage(title) }
    private var usesHomePalette: Bool { selected != "portForward" || colorScheme == .dark }

    private func color(_ home: NSColor, _ portForward: NSColor) -> Color {
        Color(usesHomePalette ? home : portForward)
    }

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 1020
            HStack(spacing: compact ? 12 : 20) {
                Text(brand).font(.system(size: 16, weight: .bold)).lineLimit(1)
                    .foregroundColor(color(MdHomeStyle.ink, MdDeviceGridStyle.ink))
                    .padding(.trailing, compact ? 4 : 24)
                tabs(padding: compact ? 10 : 16)
                Spacer(minLength: 4)
                connectionField.frame(width: compact ? 190 : 250)
                if !tools.isEmpty { accountMenu }
            }
            .padding(.leading, compact ? 96 : 102).padding(.trailing, compact ? 16 : 28)
            .frame(height: MdSwiftDevicesHeader.barHeight)
        }
        .ignoresSafeArea()
    }

    private func tabs(padding: CGFloat) -> some View {
        HStack(spacing: 0) {
            tab(title, id: "all", padding: padding)
            tab(language.text("远程协助", "遠端協助", "Remote assistance"), id: "assist", padding: padding)
            tab(language.text("收藏", "收藏", "Favorites"), id: "favorites", padding: padding)
            tab(language.text("端口映射", "埠對映", "Port forwarding"),
                id: portForwardAvailable ? "portForward" : nil, padding: padding)
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 10).fill(color(MdHomeStyle.track, MdDeviceGridStyle.track)))
    }

    private func tab(_ label: String, id: String?, padding: CGFloat) -> some View {
        let selected = id == self.selected
        return Button(action: { if let id = id, !selected { navigate(id) } }) {
            Text(label).font(.system(size: 14, weight: selected ? .bold : .regular))
                .foregroundColor(selected ? color(MdHomeStyle.ink, MdDeviceGridStyle.ink)
                    : color(MdHomeStyle.secondary, MdDeviceGridStyle.muted))
                .padding(.horizontal, padding).frame(height: 32)
                .background(RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? color(MdHomeStyle.surface, MdDeviceGridStyle.surface) : Color.clear)
                    .shadow(color: .black.opacity(selected ? 0.12 : 0), radius: 1, y: 1))
        }
        .buttonStyle(PlainButtonStyle()).disabled(id == nil)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var connectionField: some View {
        let placeholder = language.text("输入设备 ID，回车连接", "輸入裝置 ID，按 Return 鍵連線", "Device ID, then Return")
        func submit() {
            let id = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty { connect(id) }
        }
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 14))
                .foregroundColor(color(MdHomeStyle.secondary, MdDeviceGridStyle.muted)).accessibilityHidden(true)
            mdHomeIDField(placeholder, text: $deviceID, usesHomePalette: usesHomePalette, onCommit: submit)
                .font(.system(size: 14)).accessibilityLabel(Text(placeholder))
        }
        .padding(.horizontal, 14).frame(height: 36)
        .background(RoundedRectangle(cornerRadius: 10).fill(color(MdHomeStyle.surface, MdDeviceGridStyle.surface)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(color(MdHomeStyle.border, MdDeviceGridStyle.border))
            .allowsHitTesting(false))
    }

    private var accountMenu: some View {
        let account = tools.first { $0["id"] as? String == "account" || $0["id"] as? String == "login" }
        let label = account?["tooltip"] as? String ?? language.text("菜单", "選單", "Menu")
        let initial = account?["id"] as? String == "account" ? label.first.map(String.init) : nil
        let badge = tools.contains { $0["badge"] as? Bool == true }
        return mdDeviceGridMenu(Menu {
            ForEach(tools.indices, id: \.self) { index in
                if let id = tools[index]["id"] as? String {
                    if let items = tools[index]["menu"] as? [[String: Any]] {
                        if index > 0 { Divider() }
                        ForEach(items.indices, id: \.self) { itemIndex in
                            let item = items[itemIndex]
                            if item["t"] as? String == "sep" {
                                Divider()
                            } else if let value = item["id"] as? Int, let name = item["label"] as? String {
                                Button(name) { tool(id, value) }.disabled(item["enabled"] as? Bool == false)
                            }
                        }
                    } else if let name = tools[index]["tooltip"] as? String {
                        Button(name) { tool(id, nil) }
                    }
                }
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let initial = initial {
                        Text(initial.uppercased()).font(.system(size: 14, weight: .bold))
                    } else {
                        Image(systemName: account == nil ? "line.3.horizontal" : "person")
                            .font(.system(size: 15, weight: .semibold))
                    }
                }
                .foregroundColor(color(MdHomeStyle.deepGreen, MdDeviceGridStyle.deepGreen))
                .frame(width: 36, height: 36)
                .background(Circle().fill(color(MdHomeStyle.mint, MdDeviceGridStyle.mint)))
                if badge {
                    Circle().fill(Color(MdPalette.danger)).frame(width: 7, height: 7).offset(x: -2, y: 2)
                }
            }
        })
        .fixedSize().help(label).accessibilityLabel(Text(label))
    }
}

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
                cards.append(MdBannerCard(banner) { [weak self] in self?.shell?.sendPresentation(.incoming, from: banner, "banner") })
            }
            if let notice = state["notice"] as? [String: Any] {
                cards.append(MdNoticeCard(notice) { [weak self] id in self?.shell?.sendPresentation(.notice, from: notice, id) })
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
        if kind == "device" {
            let fill = online ? MdShellStyle.accent : MdShellStyle.offlineTile
            let glyph = MdShellStyle.platformGlyph(row.values["symbol"] as? String ?? "desktopcomputer", size: 12)
            mdSwiftShellGlyph(glyph, .white)
                .frame(width: 18, height: 18)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color(fill)))
        } else {
            mdSwiftShellGlyph(MdShellStyle.sidebarActionGlyph(kind, item: row.values), MdPalette.accentText)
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
