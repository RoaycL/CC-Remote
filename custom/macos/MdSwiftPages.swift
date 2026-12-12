import Combine

@available(macOS 11, *)
private extension MdSwiftPage {
    static func supports(_ kind: String) -> Bool {
        ["allDevices", "assist", "favorites", "device", "account", "portForward"].contains(kind)
    }

    static func make(_ kind: String, homeLayout: Bool) -> MdSwiftPage? {
        switch kind {
        case "allDevices" where homeLayout:
            return MdSwiftPage(kind: kind, usesHomeLayout: true) { page in
                MdSwiftDevicesGrid(page: page.state, store: .shared, send: page.actions,
                                   setVisible: page.visibility, cancelPendingAction: { [weak page] in
                    guard let page = page else { return }
                    page.shell?.cancelDeviceGridConnect(from: page)
                }, share: { [weak page] id, action in
                    guard let page = page else { return }
                    page.shell?.requestDeviceGridShare(id, action: action, from: page)
                }, openTool: { [weak page] id, tool in
                    guard let page = page else { return }
                    page.shell?.requestDeviceGridTool(id, tool, from: page)
                }, wakeDevice: { [weak page] id in
                    guard let page = page else { return }
                    page.shell?.requestDeviceGridWake(id, from: page)
                }, addDevice: { [weak page] in page?.shell?.showDeviceGridAccount() },
                   canManageSessions: { [weak page] in
                    guard let page = page else { return false }
                    return page.shell?.canManageDeviceGridSessions(from: page) == true
                }, openIncomingSessions: { [weak page] in
                    guard let page = page else { return }
                    page.shell?.openDeviceGridIncomingSessions(from: page)
                }, disconnectIncomingSessions: { [weak page] instance, ids in
                    guard let page = page else { return false }
                    return page.shell?.disconnectDeviceGridIncoming(instance, ids: ids, from: page) == true
                })
            }
        case "allDevices":
            return MdSwiftPage(kind: kind) { page in
                MdSwiftDevicesView(page: page.state, store: .shared,
                                   send: page.actions, setVisible: page.visibility)
            }
        case "assist" where homeLayout:
            return MdSwiftPage(kind: kind, usesHomeLayout: true) { page in
                MdSwiftAssistView(page: page.state, openSetup: { [weak page] in
                    guard let page = page else { return }
                    page.shell?.showRemoteSetup(from: page)
                }) { [weak page] revision, id, value, apply in
                    page?.sendAssist(id, value, revision: revision, apply: apply)
                }
            }
        case "favorites":
            return MdSwiftPage(kind: kind, usesHomeLayout: homeLayout) { page in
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
        case "portForward" where homeLayout:
            return MdSwiftPage(kind: kind, usesHomeLayout: true) { page in
                MdSwiftPortForwardView(page: page.state) { [weak page] revision, id, fields in
                    guard let page = page, page.state.values["revision"] as? Int == revision,
                          page.state.values["busy"] as? Bool != true else { return }
                    page.shell?.sendPortForward(from: page, revision, id, fields)
                }
            }
        default:
            return nil
        }
    }

    func clearAssistCode() {
        var values = state.values
        guard var device = values["device"] as? [String: Any],
              let code = device["code"] as? String, !code.isEmpty else { return }
        device["code"] = ""
        values["device"] = device
        update(values)
    }

    func performDeviceGridConnect(_ id: String) {
        guard state.values["partner"] is [String: Any] else { return }
        sendAssist("connect", id, revision: state.values["nativeCoreAssistRevision"] as? Int)
    }

    func sendAssist(_ id: String, _ value: Any?, revision: Int?, apply: (@MainActor @Sendable () -> Void)? = nil) {
        guard window != nil, state.values["nativeCoreAssistRevision"] as? Int == revision else { return }
        shell?.sendAssistPage(from: self, revision: revision, id, value, apply: apply)
    }
}

@available(macOS 11, *)
private struct MdSwiftHomeButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    let height: CGFloat
    var padding: CGFloat = 18
    var fullWidth = false
    var usesHomePalette = false

    func makeBody(configuration: Configuration) -> some View {
        let foreground = usesHomePalette
            ? (enabled ? NSColor.white : MdHomeStyle.muted)
            : (enabled ? MdPalette.color(0xFFFFFF, 0x14241C) : MdDeviceGridStyle.muted)
        let background = usesHomePalette
            ? (enabled ? MdHomeStyle.green : MdHomeStyle.track)
            : (enabled ? MdDeviceGridStyle.green : MdDeviceGridStyle.track)
        return configuration.label.font(.system(size: 14, weight: .bold))
            .foregroundColor(Color(foreground))
            .padding(.horizontal, padding)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .frame(height: height)
            .background(Capsule().fill(Color(background)))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

@available(macOS 11, *)
private struct MdSwiftAssistView: View {
    @ObservedObject var page: MdSwiftPageState
    let openSetup: () -> Void
    let send: (Int?, String, Any?, (@MainActor @Sendable () -> Void)?) -> Void

    @State private var partnerID = ""
    @State private var showCode = true

    private var language: MdDeviceGridLanguage {
        MdDeviceGridLanguage(page.values["deviceGridTitle"] as? String ?? "")
    }

    var body: some View {
        let revision = page.values["nativeCoreAssistRevision"] as? Int
        GeometryReader { viewport in
            let width = max(0, viewport.size.width - 80)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if MdSwiftRemoteSetupOverlay.hasActions(page.values) {
                        Button(MdSwiftRemoteSetupOverlay.title(language), action: openSetup)
                            .buttonStyle(MdSwiftHomeButtonStyle(height: 34, usesHomePalette: true))
                    } else if let setup = page.values["setup"] as? [[String: Any]], !setup.isEmpty {
                        setupCards(setup, revision: revision)
                    }
                    if let device = page.values["device"] as? [String: Any],
                       let partner = page.values["partner"] as? [String: Any] {
                        if width >= 920 {
                            let deviceWidth = (width - 20) * 38 / 59
                            HStack(alignment: .top, spacing: 20) {
                                deviceCard(device, revision: revision).frame(width: deviceWidth)
                                partnerCard(partner, revision: revision).frame(width: width - deviceWidth - 20)
                            }
                        } else {
                            deviceCard(device, revision: revision)
                            partnerCard(partner, revision: revision)
                        }
                    }
                }
                .padding(.horizontal, 40).padding(.top, 12).padding(.bottom, 28)
            }
        }
        .background(Color(MdHomeStyle.background))
        .ignoresSafeArea()
    }

    private func setupCards(_ rows: [[String: Any]], revision: Int?) -> some View {
        VStack(spacing: 8) {
            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                HStack(spacing: 12) {
                    Image(systemName: row["symbol"] as? String ?? "exclamationmark.triangle.fill")
                        .foregroundColor(Color(MdHomeStyle.deepGreen)).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row["title"] as? String ?? "").font(.system(size: 14, weight: .semibold))
                            .foregroundColor(Color(MdHomeStyle.ink))
                        Text(row["body"] as? String ?? "").font(.system(size: 13))
                            .foregroundColor(Color(MdHomeStyle.secondary))
                    }
                    Spacer(minLength: 8)
                    Button(row["action"] as? String ?? "") { send(revision, "setup", index, nil) }
                        .buttonStyle(MdSwiftHomeButtonStyle(height: 32, usesHomePalette: true))
                }
                .padding(14).background(MdHomeStyle.cardBackground)
            }
        }
    }

    private func deviceCard(_ device: [String: Any], revision: Int?) -> some View {
        let service = device["service"] as? Bool == true
        let temporary = device["temp"] as? Bool == true
        let id = device["id"] as? String ?? ""
        let code = device["code"] as? String ?? ""
        return VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text(language.text("让别人连我", "讓別人連我", "Let others connect to me"))
                    .font(.system(size: 20, weight: .bold))
                Spacer(minLength: 8)
                Toggle(device["allow"] as? String ?? "", isOn: Binding(get: { service }, set: {
                    send(revision, "service", $0, nil)
                }))
                .labelsHidden()
                .toggleStyle(MdSwiftAssistToggle(label: device["allow"] as? String ?? ""))
                .help(device["allow"] as? String ?? "")
            }
            .frame(minHeight: 28)
            Text(service
                 ? language.text("已开启。对方可使用设备 ID 和验证码发起连接。", "已開啟。對方可使用裝置 ID 和驗證碼發起連線。",
                                 "On. Others can connect using your device ID and verification code.")
                 : language.text("已关闭。开启后，其他设备可向本机发起远程协助。", "已關閉。開啟後，其他裝置可向本機發起遠端協助。",
                                 "Off. Turn on to allow incoming remote assistance."))
                .font(.system(size: 14)).foregroundColor(Color(MdHomeStyle.secondary))
                .frame(minHeight: 19, alignment: .leading)
            credentials(device, id: id, code: code, temporary: temporary, revision: revision)
            HStack(spacing: 10) {
                if temporary {
                    Button(language.text("复制 ID 和验证码", "複製 ID 和驗證碼", "Copy ID and code")) {
                        send(revision, "share", nil, nil)
                    }
                    .disabled(id.isEmpty || code.isEmpty)
                    .buttonStyle(MdSwiftHomeButtonStyle(height: 40, padding: 20, usesHomePalette: true))
                } else {
                    Button(device["copyId"] as? String ?? "") { send(revision, "copyId", nil, nil) }
                        .disabled(id.isEmpty)
                        .buttonStyle(MdSwiftHomeButtonStyle(height: 40, padding: 20, usesHomePalette: true))
                    Button(device["change"] as? String ?? "") { send(revision, "change", nil, nil) }
                }
                Text(device["caption"] as? String ?? "").font(.system(size: 13))
                    .foregroundColor(Color(MdHomeStyle.secondary))
            }
        }
        .foregroundColor(Color(MdHomeStyle.ink))
        .padding(26).frame(maxWidth: .infinity, alignment: .leading)
        .background(MdHomeStyle.cardBackground)
    }

    private func credentials(_ device: [String: Any], id: String, code: String, temporary: Bool,
                             revision: Int?) -> some View {
        let eyeLabel = device[showCode ? "hide" : "show"] as? String ?? ""
        return HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 0) {
                Text(language.text("设备 ID", "裝置 ID", "Device ID"))
                    .font(.system(size: 13)).foregroundColor(Color(MdHomeStyle.credentialLabel))
                    .frame(height: 18)
                Text(id.isEmpty ? "—" : id).font(.system(size: 30, weight: .bold).monospacedDigit())
                    .lineLimit(1).minimumScaleFactor(0.6).frame(height: 41)
            }
            .frame(maxWidth: 197, alignment: .leading)
            if temporary {
                VStack(alignment: .leading, spacing: 0) {
                    Text(language.text("验证码", "驗證碼", "Verification code"))
                        .font(.system(size: 13)).foregroundColor(Color(MdHomeStyle.credentialLabel))
                        .frame(height: 18)
                    HStack(spacing: 8) {
                        Text(code.isEmpty ? "—" : showCode ? code : String(repeating: "•", count: code.count))
                            .font(.system(size: 30, weight: .bold))
                            .lineLimit(1).minimumScaleFactor(0.6).frame(height: 41)
                        Button(action: { send(revision, "toggleCode", nil, { showCode.toggle() }) }) {
                            Image(systemName: showCode ? "eye" : "eye.slash").font(.system(size: 15))
                                .foregroundColor(Color(MdHomeStyle.deepGreen))
                                .frame(width: 32, height: 32)
                                .background(RoundedRectangle(cornerRadius: 8).fill(Color(MdHomeStyle.surface).opacity(0.7)))
                        }
                        .buttonStyle(PlainButtonStyle()).help(eyeLabel).accessibilityLabel(Text(eyeLabel))
                        .disabled(code.isEmpty)
                    }
                }
            } else if let method = device["method"] as? String {
                VStack(alignment: .leading, spacing: 0) {
                    Text(device["methodLabel"] as? String ?? "")
                        .font(.system(size: 13)).foregroundColor(Color(MdHomeStyle.credentialLabel))
                        .frame(height: 18)
                    Text(method).font(.system(size: 18, weight: .semibold)).frame(height: 41)
                }
            }
            Spacer(minLength: 0)
            codeSettings(device, revision: revision)
        }
        .padding(20)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(MdHomeStyle.mint)))
    }

    private func codeSettings(_ device: [String: Any], revision: Int?) -> some View {
        let methods = device["methods"] as? [[String: Any]] ?? []
        let codeMenu = device["codeMenu"] as? [[String: Any]] ?? []
        let title = device["codeSettings"] as? String ?? ""
        return mdDeviceGridMenu(Menu {
            ForEach(methods.indices, id: \.self) { index in
                let method = methods[index]
                if let id = method["id"] as? Int, let label = method["label"] as? String {
                    Button(action: { send(revision, "method", id, nil) }) {
                        if method["checked"] as? Bool == true { Label(label, systemImage: "checkmark") }
                        else { Text(label) }
                    }
                }
            }
            if device["temp"] as? Bool == true, !codeMenu.isEmpty {
                Divider()
                ForEach(codeMenu.indices, id: \.self) { index in
                    if let id = codeMenu[index]["id"] as? Int, let label = codeMenu[index]["label"] as? String {
                        Button(label) { send(revision, "codeMenu", id, nil) }
                    }
                }
            }
        } label: {
            Image(systemName: "gearshape").font(.system(size: 15))
                .foregroundColor(Color(MdHomeStyle.deepGreen)).frame(width: 32, height: 32)
        })
        .fixedSize().help(title).accessibilityLabel(Text(title))
    }

    private func partnerCard(_ partner: [String: Any], revision: Int?) -> some View {
        let title = language.text("连接别人的电脑", "連線到別人的電腦", "Connect to another computer")
        let label = language.text("对方的设备 ID", "對方的裝置 ID", "Their device ID")
        let hint = language.text("连接时再输入对方给你的验证码。", "連線時再輸入對方給你的驗證碼。",
                                 "Enter the verification code they give you when connecting.")
        func connect() {
            let id = partnerID.filter { !$0.isWhitespace }
            if !id.isEmpty { send(revision, "connect", id, nil) }
        }
        return VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.system(size: 20, weight: .bold)).frame(minHeight: 24)
            Text(label).font(.system(size: 14)).foregroundColor(Color(MdHomeStyle.secondary)).frame(height: 19)
            mdHomeIDField(partner["placeholder"] as? String ?? "", text: $partnerID, onCommit: connect)
                .font(.system(size: 16))
                .padding(.horizontal, 16).frame(height: 46)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(MdHomeStyle.surface)))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(MdHomeStyle.border))
                    .allowsHitTesting(false))
                .accessibilityLabel(Text(label))
            Button(partner["connect"] as? String ?? "", action: connect)
                .disabled(partnerID.allSatisfy(\.isWhitespace))
                .buttonStyle(MdSwiftHomeButtonStyle(height: 44, fullWidth: true, usesHomePalette: true))
            Text(hint).font(.system(size: 13)).foregroundColor(Color(MdHomeStyle.secondary)).frame(minHeight: 16)
        }
        .foregroundColor(Color(MdHomeStyle.ink))
        .padding(26).frame(maxWidth: .infinity, alignment: .leading)
        .background(MdHomeStyle.cardBackground)
    }
}

@available(macOS 11, *)
private struct MdSwiftAssistToggle: ToggleStyle {
    let label: String

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        let button = Button(action: { configuration.isOn.toggle() }) {
            Capsule().fill(Color(configuration.isOn ? MdHomeStyle.green : MdHomeStyle.dashed))
                .frame(width: 48, height: 28)
                .overlay(Circle().fill(Color(MdHomeStyle.surface)).frame(width: 22, height: 22).padding(3),
                         alignment: configuration.isOn ? .trailing : .leading)
        }
        .buttonStyle(PlainButtonStyle())
        if #available(macOS 12, *) {
            button.accessibilityRepresentation {
                Toggle(label, isOn: configuration.$isOn).toggleStyle(SwitchToggleStyle())
            }
        } else {
            button.accessibilityLabel(Text(label)).accessibilityAddTraits(configuration.isOn ? .isSelected : [])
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
        let rows = self.rows
        GeometryReader { viewport in
            ScrollView {
                if let homeTitle = page.values["deviceGridTitle"] as? String {
                    VStack(alignment: .leading, spacing: 18) {
                        heading(MdDeviceGridLanguage(homeTitle), send: send)
                        if rows.isEmpty, let empty = page.values["empty"] as? [String: String] {
                            emptyView(empty, homeLayout: true).padding(.vertical, 26).background(MdHomeStyle.cardBackground)
                        } else {
                            rowList(rows, height: viewport.size.height, homeLayout: true, revision: native?.revision, send: send)
                                .padding(10).background(MdHomeStyle.cardBackground)
                        }
                    }
                    .padding(.horizontal, 40).padding(.top, 12).padding(.bottom, 28)
                } else {
                    VStack(alignment: .trailing, spacing: 10) {
                        mdSwiftGrey(page.values["add"] as? String ?? "", height: 24) { send("add", nil) }
                        if rows.isEmpty, let empty = page.values["empty"] as? [String: String] {
                            emptyView(empty).padding(.top, 80).padding(.bottom, 28)
                        } else {
                            rowList(rows, height: viewport.size.height, homeLayout: false, revision: native?.revision, send: send)
                                .padding(.bottom, 20)
                        }
                    }
                    .frame(maxWidth: 1080)
                    .padding(.horizontal, 40)
                    .padding(.top, 15)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .coordinateSpace(name: coordinateSpace)
            .onPreferenceChange(MdVisibleDevices.self, perform: setVisible)
        }
        .background(page.values["deviceGridTitle"] == nil ? Color.clear : Color(MdHomeStyle.background))
    }

    private func heading(_ language: MdDeviceGridLanguage, send: @escaping (String, Any?) -> Void) -> some View {
        let title = language.text("收藏的设备", "收藏的裝置", "Favorite devices")
        let description = language.text("别人的电脑，连过一次就能收藏", "別人的電腦，連線過一次就能收藏",
                                        "Save someone’s computer after connecting to it.")
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).font(.system(size: 24, weight: .bold)).foregroundColor(Color(MdHomeStyle.ink))
                .fixedSize()
            Text(description).font(.system(size: 14)).foregroundColor(Color(MdHomeStyle.secondary))
            Spacer(minLength: 8)
            Button(action: { send("add", nil) }) {
                Label(page.values["add"] as? String ?? "", systemImage: "plus").font(.system(size: 13, weight: .medium))
                    .foregroundColor(Color(MdHomeStyle.deepGreen))
            }
            .buttonStyle(PlainButtonStyle()).fixedSize()
        }
        .frame(minHeight: 29)
    }

    private func rowList(_ rows: [MdSwiftDeviceRow], height: CGFloat, homeLayout: Bool,
                         revision: Int?, send: @escaping (String, Any?) -> Void) -> some View {
        let menu = page.values["menu"] as? [[String: Any]] ?? []
        let labels = page.values["swiftUI"] as? [String: String] ?? [:]
        let connect = page.values["connect"] as? String ?? ""
        return LazyVStack(spacing: 0) {
            ForEach(rows) { row in
                if homeLayout && row.id != rows.first?.id {
                    Rectangle().fill(Color(MdHomeStyle.divider))
                        .frame(height: 1).padding(.horizontal, 12)
                }
                let online = row.data["online"] as? Bool ?? store.statuses[row.id] ?? store.peers[row.id]?.online ?? false
                let tint: UInt32? = homeLayout ? (row.id == rows.first?.id ? 0x8A6F4E : 0x4E6E8A) : nil
                MdSwiftFavoriteRow(row: row, online: online, menu: menu, labels: labels, connect: connect, send: send,
                                   nativeCoreRevision: revision, homeTint: tint)
                    .equatable()
                    .background(GeometryReader { geometry in
                        let frame = geometry.frame(in: .named(coordinateSpace))
                        let visible = frame.maxY > 0 && frame.minY < height
                        Color.clear.preference(key: MdVisibleDevices.self, value: visible ? [row.id] : [])
                    })
                    .padding(.bottom, homeLayout ? 0 : 8)
            }
        }
    }

    private func emptyView(_ empty: [String: String], homeLayout: Bool = false) -> some View {
        let muted = homeLayout ? MdHomeStyle.muted : MdShellStyle.textMuted
        let ink = homeLayout ? MdHomeStyle.ink : MdShellStyle.text
        return VStack(spacing: 0) {
            mdSwiftDeviceGlyph("bookmark", size: 28)
                .foregroundColor(Color(muted)).frame(width: 40, height: 40)
            mdSwiftLabel(empty["title"] ?? "", 14, ink, weight: .medium)
                .frame(height: 19).padding(.top, 12)
            mdSwiftLabel(empty["hint"] ?? "", 12.5, muted)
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
    let homeTint: UInt32?
    @State private var hovering = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.online == rhs.online && lhs.labels == rhs.labels &&
            lhs.connect == rhs.connect && lhs.nativeCoreRevision == rhs.nativeCoreRevision && lhs.homeTint == rhs.homeTint &&
            NSArray(array: lhs.menu).isEqual(to: rhs.menu)
    }

    var body: some View {
        if let tint = homeTint { homeRow(tint) } else { legacyRow }
    }

    private func homeRow(_ tint: UInt32) -> some View {
        let name = row.data["name"] as? String ?? row.id
        let id = row.id.allSatisfy { $0.isASCII && $0.isNumber }
            ? row.id.replacingOccurrences(of: "(?<=\\d)(?=(\\d{3})+$)", with: " ", options: .regularExpression)
            : row.id
        return HStack(spacing: 14) {
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 6).fill(Color(MdPalette.rgb(tint)))
                    .frame(width: 64, height: 40)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text(name).font(.system(size: 14, weight: .bold)).foregroundColor(Color(MdHomeStyle.ink))
                    Text("ID \(id)").font(.system(size: 13)).foregroundColor(Color(MdHomeStyle.secondary))
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(height: 64).contentShape(Rectangle())
            .onTapGesture(perform: open)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { send("open", row.id) }
            menuButton
            Button(connect) { send("connect", row.id) }
                .buttonStyle(MdSwiftHomeButtonStyle(height: 36, usesHomePalette: true))
        }
        .padding(.horizontal, 12).frame(height: 64)
    }

    private var legacyRow: some View {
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
            .onTapGesture(perform: open)
            mdSwiftGrey(connect, height: 22) { send("connect", row.id) }
            menuButton
        }
        .padding(.leading, 15).padding(.trailing, 14).frame(height: 56)
        .background(mdSwiftSurface(hovering ? 0xF2F3F5 : 0xF7F8FA, 0xEBEDF0, radius: 6))
        .onHover { hovering = $0 }
    }

    private var menuButton: some View {
        MdSwiftControl(make: {
            let tint = homeTint == nil ? MdShellStyle.textMuted : MdHomeStyle.secondary
            let button = MdIconButton(symbol: "ellipsis", size: 14, tint: tint)
            button.layer?.cornerRadius = 4
            return button
        }, click: { button in
            if let choice = MdNativeMenu.popUp(menu, below: button, alignLeft: false) {
                send("menu", ["peer": row.id, "choice": choice])
            }
        })
        .frame(width: 24, height: 22)
    }

    private func open() {
        send("open", row.id)
        MdDoubleClickFollow.arm { send(nativeCoreRevision == nil ? "connect" : "followConnect", row.id) }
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
        let waking = !online && hero["self"] as? Bool != true && hero["waking"] as? Bool == true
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
                if !canWake && !waking && wallpaper == nil {
                    mdSwiftDeviceGlyph(MdDevicePage.platformSymbol(platform), size: 52)
                        .foregroundColor(.white.opacity(0.45)).frame(width: 72, height: 72)
                }
                if online && !connected {
                    enterButton
                }
                if connected {
                    connectedOverlay
                }
                if waking {
                    MdDeviceGridWakeControl(waking: true, title: hero["powerTip"] as? String ?? "", wake: {})
                } else if canWake {
                    MdSwiftControl(make: { MdPowerButton(busy: false) }, tip: hero["powerTip"] as? String,
                                   click: { _ in send("wake", nil) })
                        .frame(width: 72, height: 72)
                }
                if canWake || waking {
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
