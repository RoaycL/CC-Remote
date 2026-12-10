import Combine

@available(macOS 11, *)
private extension MdSwiftPage {
    static func supports(_ kind: String) -> Bool {
        ["allDevices", "favorites", "device", "account"].contains(kind)
    }

    static func make(_ kind: String) -> MdSwiftPage? {
        switch kind {
        case "allDevices":
            return MdSwiftPage(kind: kind) { page in
                MdSwiftDevicesView(page: page.state, store: .shared,
                                   send: page.actions, setVisible: page.visibility)
            }
        case "favorites":
            return MdSwiftPage(kind: kind) { page in
                let send: (String, Any?) -> Void = { [weak page] id, value in
                    guard let page = page, page.window != nil else { return }
                    page.shell?.sendDartFavorites(from: page, id, value)
                }
                return MdSwiftFavoritesView(page: page.state, store: .shared,
                                            send: send, setVisible: page.visibility)
            }
        case "device":
            return MdSwiftPage(kind: kind) { page in
                let send = page.actions
                return MdSwiftDetailView(page: page.state, send: { [weak page] revision, id, value in
                    if let revision = revision {
                        page?.shell?.sendBootstrapDevice(revision, id, value)
                    } else {
                        send(id, value)
                    }
                }, image: page.images, blurredImage: page.blurredImages)
            }
        case "account":
            return MdSwiftPage(kind: kind) { page in
                MdSwiftAccountView(page: page.state, send: page.actions, image: page.images)
            }
        default:
            return nil
        }
    }
}

@available(macOS 11, *)
private struct MdSwiftControl: NSViewRepresentable {
    let make: () -> MdHotView
    var tip: String? = nil
    var click: ((MdHotView) -> Void)? = nil

    func makeNSView(context: Context) -> MdHotView { make() }

    func updateNSView(_ view: MdHotView, context: Context) {
        let hadAction = view.onClick != nil
        view.toolTip = tip
        if let click = click {
            view.onClick = { [weak view] in
                if let view = view { click(view) }
            }
        } else {
            view.onClick = nil
        }
        if hadAction != (view.onClick != nil) { view.window?.invalidateCursorRects(for: view) }
    }
}

@available(macOS 11, *)
private func mdSwiftSurface(_ fill: UInt32, _ border: UInt32, radius: CGFloat = 8) -> some View {
    RoundedRectangle(cornerRadius: radius)
        .fill(Color(NSColor(md: fill)))
        .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(Color(NSColor(md: border))))
}

@available(macOS 11, *)
private func mdSwiftLabel(_ text: String, _ size: CGFloat, _ color: NSColor = MdShellStyle.text,
                          weight: Font.Weight = .regular) -> some View {
    Text(text).font(.system(size: size, weight: weight)).foregroundColor(Color(color)).lineLimit(1)
}

@available(macOS 11, *)
@MainActor
private func mdSwiftLabelWidth(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular) -> CGFloat {
    ceil(MdShellStyle.label(text, .systemFont(ofSize: size, weight: weight), MdShellStyle.text).fittingSize.width)
}

@available(macOS 11, *)
@MainActor
private func mdSwiftGrey(_ title: String, height: CGFloat, action: @escaping () -> Void) -> some View {
    MdSwiftControl(make: { MdGreyButton(title, height: height) }, click: { _ in action() })
        .id(title)
        .frame(width: max(72, mdSwiftLabelWidth(title, size: 13) + 28), height: height)
}

@available(macOS 11, *)
private struct MdSwiftFavoritesView: View {
    @ObservedObject var page: MdSwiftPageState
    @ObservedObject var store: MdSwiftBridgeStore
    let send: (String, Any?) -> Void
    let setVisible: (Set<String>) -> Void

    private let coordinateSpace = "mdFavoritesScroll"

    private var rows: [MdSwiftDeviceRow] {
        let rows = (page.values["rows"] as? [[String: Any]] ?? []).compactMap(MdSwiftDeviceRow.init)
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = Set(store.favoriteIDs)
        return store.favoriteIDs.compactMap { byID[$0] } + rows.filter { !ordered.contains($0.id) }
    }

    var body: some View {
        let native = page.favoritesActions
        let send = native?.send ?? self.send
        GeometryReader { viewport in
            ScrollView {
                VStack(alignment: .trailing, spacing: 10) {
                    mdSwiftGrey(page.values["add"] as? String ?? "", height: 24) { send("add", nil) }
                    let rows = self.rows
                    if rows.isEmpty, let empty = page.values["empty"] as? [String: String] {
                        emptyView(empty).padding(.top, 80).padding(.bottom, 28)
                    } else {
                        let menu = page.values["menu"] as? [[String: Any]] ?? []
                        let labels = page.values["swiftUI"] as? [String: String] ?? [:]
                        let connect = page.values["connect"] as? String ?? ""
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { row in
                                let online = row.data["online"] as? Bool ??
                                    store.statuses[row.id] ?? store.peers[row.id]?.online ?? false
                                MdSwiftFavoriteRow(row: row, online: online, menu: menu,
                                                   labels: labels, connect: connect, send: send,
                                                   nativeCoreRevision: native?.revision)
                                    .equatable()
                                    .background(GeometryReader { geometry in
                                        let frame = geometry.frame(in: .named(coordinateSpace))
                                        let visible = frame.maxY > 0 && frame.minY < viewport.size.height
                                        Color.clear.preference(key: MdVisibleDevices.self, value: visible ? [row.id] : [])
                                    })
                                    .padding(.bottom, 8)
                            }
                        }
                        .padding(.bottom, 20)
                    }
                }
                .frame(maxWidth: 1080)
                .padding(.horizontal, 40)
                .padding(.top, 15)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .coordinateSpace(name: coordinateSpace)
            .onPreferenceChange(MdVisibleDevices.self, perform: setVisible)
        }
    }

    private func emptyView(_ empty: [String: String]) -> some View {
        VStack(spacing: 0) {
            mdSwiftDeviceGlyph("bookmark", size: 28)
                .foregroundColor(Color(MdShellStyle.textMuted)).frame(width: 40, height: 40)
            mdSwiftLabel(empty["title"] ?? "", 14, weight: .medium)
                .frame(height: 19).padding(.top, 12)
            mdSwiftLabel(empty["hint"] ?? "", 12.5, MdShellStyle.textMuted)
                .frame(height: 17).padding(.top, 6)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity).frame(height: 100)
    }
}

@available(macOS 11, *)
private struct MdSwiftFavoriteRow: View, Equatable {
    let row: MdSwiftDeviceRow
    let online: Bool
    let menu: [[String: Any]]
    let labels: [String: String]
    let connect: String
    let send: (String, Any?) -> Void
    let nativeCoreRevision: Int?
    @State private var hovering = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.online == rhs.online && lhs.labels == rhs.labels &&
            lhs.connect == rhs.connect && lhs.nativeCoreRevision == rhs.nativeCoreRevision &&
            NSArray(array: lhs.menu).isEqual(to: rhs.menu)
    }

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 10) {
                mdSwiftDeviceGlyph(row.data["symbol"] as? String ?? "desktopcomputer", size: 15, weight: .semibold)
                    .foregroundColor(.white).frame(width: 32, height: 32)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(MdShellStyle.accent)))
                mdSwiftLabel(row.data["name"] as? String ?? "", 14)
                Circle().fill(Color(online ? MdShellStyle.online : MdShellStyle.offlineTile))
                    .frame(width: 6, height: 6)
                    .accessibility(label: Text(labels[online ? "online" : "offline"] ?? ""))
                Spacer(minLength: 6)
            }
            .frame(height: 56)
            .contentShape(Rectangle())
            .onTapGesture {
                send("open", row.id)
                MdDoubleClickFollow.arm { send(nativeCoreRevision == nil ? "connect" : "followConnect", row.id) }
            }
            mdSwiftGrey(connect, height: 22) { send("connect", row.id) }
            MdSwiftControl(make: {
                let button = MdIconButton(symbol: "ellipsis", size: 14, tint: MdShellStyle.textMuted)
                button.layer?.cornerRadius = 4
                return button
            }, click: { button in
                if let choice = MdNativeMenu.popUp(menu, below: button, alignLeft: false) {
                    send("menu", ["peer": row.id, "choice": choice])
                }
            })
            .frame(width: 24, height: 22)
        }
        .padding(.leading, 15).padding(.trailing, 14).frame(height: 56)
        .background(mdSwiftSurface(hovering ? 0xF2F3F5 : 0xF7F8FA, 0xEBEDF0, radius: 6))
        .onHover { hovering = $0 }
    }
}

@available(macOS 11, *)
private struct MdSwiftDetailView: View {
    @ObservedObject var page: MdSwiftPageState
    let send: (Int?, String, Any?) -> Void
    let image: (String?) -> NSImage?
    let blurredImage: (String?) -> NSImage?

    var body: some View {
        GeometryReader { viewport in
            let width = max(0, min(600, viewport.size.width - 80))
            let state = page.values
            let revision = state["bootstrapDeviceRevision"] as? Int
            let send: (String, Any?) -> Void = { self.send(revision, $0, $1) }
            let hero = state["hero"] as? [String: Any] ?? [:]
            ScrollView {
                VStack(spacing: 14) {
                    if let sessions = state["sessions"] as? [String: Any] {
                        MdSwiftDeviceSessions(sessions: sessions, send: send)
                            .id(state["id"] as? String ?? "")
                    }
                    VStack(spacing: 0) {
                        MdSwiftDeviceHero(hero: hero, send: send,
                                          wallpaper: image(hero["wallpaper"] as? String),
                                          blurredWallpaper: blurredImage(hero["wallpaper"] as? String))
                            .frame(width: width, height: round(width / 2.5))
                        Color(NSColor(md: 0xEBEBEB)).frame(height: 1)
                        tools(state, width: width, send: send)
                    }
                    .background(Color(MdPalette.surface))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(NSColor(md: 0xEBEBEB))))
                    .shadow(color: .black.opacity(0.04), radius: 10, y: 2)
                }
                .frame(width: width)
                .padding(.top, 30).padding(.bottom, 28)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func tools(_ state: [String: Any], width: CGFloat,
                       send: @escaping (String, Any?) -> Void) -> some View {
        let tools = state["tools"] as? [[String: Any]] ?? []
        let menu = state["moreMenu"] as? [[String: Any]] ?? []
        let each = max(0, width - 53 - CGFloat(max(0, tools.count - 1))) / CGFloat(max(1, tools.count))
        return HStack(spacing: 0) {
            ForEach(tools.indices, id: \.self) { i in
                let tool = tools[i]
                let id = tool["id"] as? String ?? ""
                let symbol = tool["symbol"] as? String ?? ""
                let label = tool["label"] as? String
                let enabled = tool["enabled"] as? Bool == true
                if i > 0 { toolDivider }
                MdSwiftControl(make: { MdToolItem(symbol: symbol, label: label, enabled: enabled) },
                               click: enabled ? { _ in send("tool", id) } : nil)
                    .id([id, symbol, label ?? "", String(enabled)])
                    .frame(width: each, height: 43)
            }
            if tools.isEmpty { Spacer(minLength: 0) }
            toolDivider
            MdSwiftControl(make: { MdToolItem(symbol: "square.grid.2x2", label: nil, enabled: true) },
                           tip: state["more"] as? String, click: { button in
                if menu.isEmpty { send("more", nil) }
                else if let choice = MdNativeMenu.popUp(menu, below: button, alignLeft: false) {
                    send("moreMenu", choice)
                }
            })
            .frame(width: 52, height: 43)
        }
        .frame(height: 43)
    }

    private var toolDivider: some View { Color(NSColor(md: 0xF0F0F0)).frame(width: 1, height: 18) }
}

@available(macOS 11, *)
private struct MdSwiftDeviceHero: View {
    let hero: [String: Any]
    let send: (String, Any?) -> Void
    let wallpaper: NSImage?
    let blurredWallpaper: NSImage?
    @State private var hovering = false

    var body: some View {
        let online = hero["online"] as? Bool == true
        let connected = hero["connected"] as? Bool == true
        let canWake = hero["canWake"] as? Bool == true
        let previewActive = online && (connected || hovering)
        let platform = hero["platform"] as? String ?? ""
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                if let wallpaper = wallpaper {
                    ZStack {
                        Image(nsImage: wallpaper).resizable().scaledToFill()
                            .frame(width: size.width, height: size.height).clipped()
                        if let blurredWallpaper = blurredWallpaper {
                            Image(nsImage: blurredWallpaper).resizable().scaledToFill()
                                .frame(width: size.width, height: size.height).clipped()
                                .opacity(previewActive ? 1 : 0)
                        }
                    }
                    .scaleEffect(previewActive ? MdPalette.wallpaperPreviewScale : 1)
                    .allowsHitTesting(false)
                } else {
                    MdSwiftPreviewGradient(platform: platform).allowsHitTesting(false)
                }
                if !online { Color(MdPalette.wallpaperMask) }
                if !canWake && wallpaper == nil {
                    mdSwiftDeviceGlyph(MdDevicePage.platformSymbol(platform), size: 52)
                        .foregroundColor(.white.opacity(0.45)).frame(width: 72, height: 72)
                }
                if online && !connected {
                    enterButton
                }
                if connected {
                    connectedOverlay
                }
                if canWake {
                    let busy = hero["waking"] as? Bool == true
                    MdSwiftControl(make: { MdPowerButton(busy: busy) }, tip: hero["powerTip"] as? String,
                                   click: busy ? nil : { _ in send("wake", nil) })
                        .id(busy)
                        .frame(width: 72, height: 72)
                    caption(hero["caption"] as? String ?? "",
                            color: hero["captionError"] as? Bool == true
                                ? NSColor(md: 0xB4232A) : MdShellStyle.textSecondary,
                            size: size, alignment: 0.78, inset: 32)
                }
                if hero["self"] as? Bool == true {
                    caption(hero["selfText"] as? String ?? "", color: MdShellStyle.textMuted,
                            size: size, alignment: 0.62, inset: 16)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        }
    }

    private var enterButton: some View {
        Button(action: { send("enter", nil) }) {
            ZStack(alignment: .bottom) {
                Color.clear
                // Like UU: the label sits near the bottom of the preview.
                HStack(spacing: 8) {
                    mdSwiftLabel(hero["enter"] as? String ?? "", 16, .white, weight: .semibold)
                    mdSwiftDeviceGlyph("arrow.right", size: 16, weight: .semibold)
                        .foregroundColor(.white).frame(width: 20, height: 20)
                }
                .shadow(color: .black.opacity(0.2), radius: 6)
                .offset(x: hovering ? 6 : 0)
                .opacity(hovering ? 1 : 0)
                .padding(.bottom, 30)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .onHover { hot in withAnimation(.easeInOut(duration: 0.15)) { hovering = hot } }
    }

    private var connectedOverlay: some View {
        let title = hero["showWindow"] as? String ?? ""
        return VStack(spacing: 0) {
            ZStack(alignment: .top) {
                mdSwiftDeviceGlyph("wifi", size: 26, weight: .semibold)
                    .frame(width: 80, height: 32).padding(.top, 4)
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(Color.white.opacity(0.82), lineWidth: 3)
                    .frame(width: 68, height: 40).padding(.top, 34)
            }
            .foregroundColor(.white.opacity(0.82)).frame(height: 74)
            mdSwiftLabel(hero["connectedText"] as? String ?? "", 13, .white.withAlphaComponent(0.78))
                .padding(.top, 16)
            MdSwiftControl(make: { MdFilledButton(title) }, click: { _ in send("showWindow", nil) })
                .id(title)
                .frame(width: max(124, mdSwiftLabelWidth(title, size: 14) + 32), height: 30)
                .padding(.top, 22)
        }
    }

    private func caption(_ text: String, color: NSColor, size: CGSize, alignment: CGFloat,
                         inset: CGFloat) -> some View {
        mdSwiftLabel(text, 12, color)
            .frame(width: max(0, size.width - 2 * inset), height: 16)
            .position(x: size.width / 2, y: round((size.height - 16) * (1 + alignment) / 2) + 8)
            .allowsHitTesting(false)
    }
}

@available(macOS 11, *)
private struct MdSwiftPreviewGradient: NSViewRepresentable {
    let platform: String

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let backing = view.layer, backing.sublayers?.first?.name != platform else { return }
        let gradient = MdDevicePage.gradient(platform)
        gradient.name = platform
        gradient.frame = view.bounds
        gradient.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        backing.sublayers = [gradient]
    }
}

@available(macOS 11, *)
private struct MdSwiftDeviceSessions: View {
    let sessions: [String: Any]
    let send: (String, Any?) -> Void
    @State private var expanded = false

    var body: some View {
        VStack(spacing: 0) {
            header
            if expanded {
                MdSwiftSessionRows(groups: sessions["groups"] as? [[String: Any]] ?? [],
                                   format: sessions["elapsed"] as? String ?? "{0}", send: send)
                    .padding(.top, 6).padding(.bottom, 8)
                    .padding(.leading, 16).padding(.trailing, 12)
            }
        }
        .background(Color(MdPalette.surface))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(NSColor(md: 0xD6EDFF))))
    }

    private var header: some View {
        let title = sessions["all"] as? String ?? ""
        let busy = sessions["allBusy"] as? Bool == true
        let width = mdSwiftLabelWidth(title, size: 13) + 16
        return ZStack(alignment: .trailing) {
            Button(action: { expanded.toggle() }) {
                HStack(spacing: 0) {
                    mdSwiftDeviceGlyph("display", size: 15, weight: .medium)
                        .foregroundColor(Color(MdPalette.accentText)).frame(width: 18, height: 18)
                        .padding(.trailing, 10)
                    mdSwiftLabel(sessions["title"] as? String ?? "", 16, MdPalette.accentText, weight: .bold)
                        .fixedSize()
                    Color(MdShellStyle.accent).opacity(0.3).frame(width: 1, height: 14)
                        .padding(.horizontal, 12)
                    mdSwiftLabel(sessions["headline"] as? String ?? "", 14, MdPalette.accentText)
                    Spacer(minLength: width + 20)
                    mdSwiftDeviceGlyph(expanded ? "chevron.up" : "chevron.down", size: 12, weight: .semibold)
                        .foregroundColor(Color(MdPalette.accentText)).frame(width: 26, height: 26)
                }
                .padding(.leading, 16).padding(.trailing, 12).frame(height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            MdSwiftControl(make: { MdOutlineButton(title, height: 24, enabled: !busy) },
                           click: busy ? nil : { _ in send("disconnectAll", nil) })
                .id([title, String(busy)]).frame(width: width, height: 24).padding(.trailing, 46)
        }
        .background(Color(NSColor(md: 0xDEF0FF)))
    }
}

@available(macOS 11, *)
private struct MdSwiftSessionRows: View {
    let groups: [[String: Any]]
    let format: String
    let send: (String, Any?) -> Void
    private let ticks = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(groups.indices, id: \.self) { i in
                let group = groups[i]
                mdSwiftLabel(group["label"] as? String ?? "", 12, MdShellStyle.textMuted, weight: .medium)
                    .frame(height: 16).padding(.top, 6).padding(.bottom, 2)
                let rows = group["rows"] as? [[String: Any]] ?? []
                ForEach(rows.compactMap(MdSwiftDeviceRow.init)) { row in
                    sessionRow(row)
                }
            }
        }
    }

    private func sessionRow(_ row: MdSwiftDeviceRow) -> some View {
        let busy = row.data["busy"] as? Bool == true
        let disconnect = row.data["disconnect"] as? String ?? ""
        let since = Date(timeIntervalSince1970: (row.data["since"] as? Double ?? 0) / 1000)
        return HStack(spacing: 12) {
            mdSwiftDeviceGlyph(row.data["symbol"] as? String ?? "pc", size: 18, weight: .medium)
                .foregroundColor(.white).frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color(MdShellStyle.accent)))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    mdSwiftLabel(row.data["name"] as? String ?? "", 15)
                    if let me = row.data["me"] as? String { tag(me, filled: true) }
                }.frame(height: 20)
                HStack(spacing: 6) {
                    tag(row.data["type"] as? String ?? "", filled: false)
                    MdSwiftSessionElapsed(since: since, format: format, ticks: ticks)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            MdSwiftControl(make: { MdOutlineButton(disconnect, height: 28, minWidth: 80, enabled: !busy) },
                           click: busy ? nil : { _ in send("disconnect", row.id) })
                .id([disconnect, String(busy)])
                .frame(width: max(80, mdSwiftLabelWidth(disconnect, size: 13) + 24), height: 28)
        }
        .frame(height: 58)
    }

    private func tag(_ text: String, filled: Bool) -> some View {
        mdSwiftLabel(text, 11, filled ? MdPalette.accentText : MdShellStyle.textSecondary)
            .fixedSize().padding(.horizontal, 4).frame(height: 18)
            .background(RoundedRectangle(cornerRadius: 2)
                .fill(filled ? Color(MdShellStyle.accentSoft) : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 2)
                .strokeBorder(filled ? Color.clear : Color(NSColor(md: 0xC9CDD4))))
    }
}

@available(macOS 11, *)
private struct MdSwiftSessionElapsed: View {
    let since: Date
    let format: String
    let ticks: Publishers.Autoconnect<Timer.TimerPublisher>
    @State private var now = Date()

    var body: some View {
        let total = max(0, Int(now.timeIntervalSince(since)))
        let time = String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
        Text(format.replacingOccurrences(of: "{0}", with: time))
            .font(.system(size: 12).monospacedDigit()).lineLimit(1)
            .foregroundColor(Color(MdShellStyle.textSecondary))
            .onReceive(ticks) { now = $0 }
    }
}

@available(macOS 11, *)
private struct MdSwiftAccountView: View {
    @ObservedObject var page: MdSwiftPageState
    let send: (String, Any?) -> Void
    let image: (String?) -> NSImage?

    var body: some View {
        GeometryReader { viewport in
            let width = max(0, min(680, viewport.size.width - 72))
            let sections = page.values["sections"] as? [[String: Any]] ?? []
            ScrollView {
                VStack(spacing: 22) {
                    header(page.values)
                    ForEach(sections.indices, id: \.self) { i in section(sections[i]) }
                }
                .frame(width: width)
                .padding(.top, 24).padding(.bottom, 28)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func header(_ state: [String: Any]) -> some View {
        let title = state["signOut"] as? String ?? ""
        return HStack(spacing: 0) {
            avatar(state).padding(.trailing, 14)
            GeometryReader { textArea in
                identity(state, width: textArea.size.width)
            }
            .padding(.trailing, 12)
            MdSwiftControl(make: { MdSignOutButton(title) }, click: { _ in send("signOut", nil) })
                .id(title).frame(width: mdSwiftLabelWidth(title, size: 12.5, weight: .medium) + 29, height: 30)
        }
        .padding(.leading, 18).padding(.trailing, 16).frame(height: 88)
        .background(mdSwiftSurface(0xFAFAFA, 0xEBEBEB))
    }

    private func avatar(_ state: [String: Any]) -> some View {
        let busy = state["busy"] as? Bool == true
        let key = state["avatar"] as? String
        let initial = state["initial"] as? String ?? "?"
        let change = state["avatarChange"] as? String ?? ""
        let menu = state["avatarMenu"] as? [[String: Any]]
        return MdSwiftControl(make: {
            MdAvatarView(image: image(key), initial: initial, busy: busy, change: change)
        }, tip: state["avatarTip"] as? String, click: busy ? nil : { avatar in
            if let menu = menu {
                if let choice = MdNativeMenu.popUp(menu, below: avatar, alignLeft: true) { send("avatar", choice) }
            } else {
                send("avatar", 0)
            }
        })
        .id([key ?? "", initial, change, String(busy)])
        .frame(width: 56, height: 56)
    }

    private func identity(_ state: [String: Any], width: CGFloat) -> some View {
        let name = state["name"] as? String ?? ""
        let nameWidth = min(mdSwiftLabelWidth(name, size: 16, weight: .semibold) + 1, max(0, width - 20)) + 20
        let handle = state["handle"] as? String ?? ""
        let retry = state["retry"] as? String
        let retryWidth = retry.map { mdSwiftLabelWidth($0, size: 12) + 1 } ?? 0
        return VStack(alignment: .leading, spacing: 4) {
            MdSwiftControl(make: { MdNameLine(name, maxWidth: width) }, tip: state["nameTip"] as? String,
                           click: { _ in send("nickname", nil) })
                .id([name, String(Double(width))]).frame(width: nameWidth, height: 21)
            HStack(spacing: 0) {
                MdSwiftSelectableLabel(text: handle)
                    .frame(width: max(0, min(mdSwiftLabelWidth(handle, size: 12) + 2, width - retryWidth)), height: 16)
                if let retry = retry {
                    Button(action: { send("retry", nil) }) {
                        mdSwiftLabel(retry, 12, MdPalette.accentText)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
            .frame(height: 16)
        }
        .padding(.top, 22)
    }

    private func section(_ section: [String: Any]) -> some View {
        let rows = section["rows"] as? [[String: Any]] ?? []
        return VStack(spacing: 8) {
            HStack {
                mdSwiftLabel(section["title"] as? String ?? "", 13, MdShellStyle.textSecondary, weight: .semibold)
                Spacer(minLength: 0)
                if let trailing = section["trailing"] as? String {
                    mdSwiftLabel(trailing, 12, MdShellStyle.textMuted)
                }
            }
            .padding(.horizontal, 4).frame(height: 18)
            VStack(spacing: 0) {
                if rows.isEmpty, let empty = section["empty"] as? String {
                    mdSwiftLabel(empty, 12, MdShellStyle.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).frame(height: 48)
                }
                ForEach(rows.indices, id: \.self) { i in
                    if i > 0 { Color(NSColor(md: 0xF0F0F0)).frame(height: 1).padding(.leading, 56) }
                    let row = rows[i]
                    if let id = row["id"] as? String {
                        MdSwiftAccountLink(row: row) { send("row", id) }
                    } else {
                        deviceRow(row)
                    }
                }
            }
            .background(mdSwiftSurface(0xFAFAFA, 0xEBEBEB))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private func deviceRow(_ row: [String: Any]) -> some View {
        let online = row["online"] as? Bool == true
        return HStack(spacing: 0) {
            mdSwiftAccountGlyph(row["symbol"] as? String ?? "desktopcomputer", dim: !online)
                .frame(height: 54, alignment: .center).frame(height: 56, alignment: .top)
                .padding(.trailing, 14)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    mdSwiftLabel(row["label"] as? String ?? "", 14, weight: .medium)
                    if let tag = row["tag"] as? String {
                        mdSwiftLabel(tag, 10.5, MdPalette.accentText).fixedSize()
                            .padding(.horizontal, 5).frame(height: 16)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color(MdShellStyle.accentSoft)))
                    }
                }
                .frame(height: 19)
                Text(row["detail"] as? String ?? "").font(.system(size: 12).monospacedDigit()).lineLimit(1)
                    .foregroundColor(Color(MdShellStyle.textMuted)).frame(height: 16)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 12)
            HStack(spacing: 5) {
                Circle().fill(Color(online ? MdShellStyle.online : NSColor(md: 0xD0D2D6)))
                    .frame(width: 6, height: 6)
                mdSwiftLabel(row["status"] as? String ?? "", 11.5,
                             online ? NSColor(md: 0x248A3D) : MdShellStyle.textMuted, weight: .medium)
            }
            .fixedSize().padding(.horizontal, 8).frame(height: 22)
            .background(Capsule().fill(Color(NSColor(md: online ? 0xE8F8EC : 0xF0F1F3))))
        }
        .padding(.horizontal, 14).frame(height: 56)
    }
}

@available(macOS 11, *)
private struct MdSwiftSelectableLabel: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSTextField {
        let field = MdShellStyle.label(text, .systemFont(ofSize: 12), MdShellStyle.textSecondary)
        field.isSelectable = true
        return field
    }

    func updateNSView(_ view: NSTextField, context: Context) {
        if view.stringValue != text { view.stringValue = text }
    }
}

@available(macOS 11, *)
private struct MdSwiftAccountLink: View {
    let row: [String: Any]
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let trailing = hovering ? MdPalette.accentText : MdShellStyle.textMuted
        Button(action: action) {
            HStack(spacing: 0) {
                mdSwiftAccountGlyph(row["symbol"] as? String ?? "lock", dim: false).padding(.trailing, 14)
                mdSwiftLabel(row["label"] as? String ?? "", 14, weight: .medium)
                Spacer(minLength: 12)
                mdSwiftLabel(row["value"] as? String ?? "", 12.5, trailing).padding(.trailing, 4)
                mdSwiftDeviceGlyph("arrow.up.right", size: 10, weight: .semibold)
                    .foregroundColor(Color(trailing)).frame(width: 14, height: 14)
            }
            .padding(.horizontal, 14).frame(height: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .background(hovering ? Color(NSColor(md: 0xF5F5F5)) : Color.clear)
        .onHover { hovering = $0 }
    }
}

@available(macOS 11, *)
private func mdSwiftAccountGlyph(_ symbol: String, dim: Bool) -> some View {
    mdSwiftDeviceGlyph(symbol, size: 13, weight: .medium)
        .foregroundColor(Color(dim ? MdShellStyle.offlineTile : MdPalette.accentText))
        .frame(width: 28, height: 28)
        .background(RoundedRectangle(cornerRadius: 7)
            .fill(Color(dim ? NSColor(md: 0xF0F1F3) : MdShellStyle.accentSoft)))
}
