import SwiftUI

@available(macOS 11, *)
private final class MdSwiftPage: MdNativePage {
    private let pageKind: String
    override var kind: String { pageKind }
    let usesHomeLayout: Bool
    let state = MdSwiftPageState()
    var visibleIDs: Set<String> = []
    var tracksPeers: Bool { kind == "allDevices" || kind == "favorites" }

    init<Content: View>(kind: String, usesHomeLayout: Bool = false, content: (MdSwiftPage) -> Content) {
        pageKind = kind
        self.usesHomeLayout = usesHomeLayout
        super.init(frame: .zero)
        let hosting = NSHostingView(rootView: content(self))
        if #available(macOS 13, *) { hosting.sizingOptions = [] }
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func update(_ state: [String: Any]) {
        self.state.update(state)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard kind != "assist", kind != "portForward" else { return }
        if window != nil {
            MdSwiftBridgeStore.shared.attach(self)
        } else {
            MdSwiftBridgeStore.shared.detach(self)
        }
    }

    var actions: (String, Any?) -> Void {
        { [weak self] id, value in
            guard let self = self, self.window != nil else { return }
            self.send(id, value)
        }
    }

    var visibility: (Set<String>) -> Void {
        { [weak self] ids in self?.visibleIDs = ids }
    }

    func imageDidLoad(_ key: String) {
        let hero = state.values["hero"] as? [String: Any]
        if hero?["wallpaper"] as? String == key || state.values["avatar"] as? String == key {
            state.objectWillChange.send()
        }
    }

    var images: (String?) -> NSImage? {
        { [weak self] key in self?.shell?.image(key) }
    }

    var blurredImages: (String?) -> NSImage? {
        { [weak self] key in self?.shell?.blurredImage(key) }
    }
}

@available(macOS 11, *)
private final class MdSwiftPageState: ObservableObject {
    @Published private(set) var values: [String: Any] = [:]
    var allDevicesActions: (revision: Int, send: (String, Any?) -> Void)?
    var favoritesActions: (revision: Int, send: (String, Any?) -> Void)?

    func update(_ state: [String: Any]) {
        if !NSDictionary(dictionary: values).isEqual(to: state) {
            values = state
        }
    }
}

@available(macOS 11, *)
private extension MdSwiftPageState {
    var deviceGroups: [[String: Any]] { values["groups"] as? [[String: Any]] ?? [] }

    func deviceGroup(_ id: String) -> [String: Any]? {
        deviceGroups.first { $0["id"] as? String == id }
    }

    func deviceGridRows(in section: String) -> [MdSwiftDeviceRow] {
        guard let group = deviceGroup(section), group["open"] as? Bool == true,
              let rows = group["rows"] as? [[String: Any]] else { return [] }
        return rows.compactMap(MdSwiftDeviceRow.init)
    }

    func deviceGridRow(_ id: String) -> MdSwiftDeviceRow? {
        (deviceGridRows(in: "computer") + deviceGridRows(in: "mobile")).first { $0.id == id }
    }

    func canWakeDeviceInGrid(_ id: String) -> Bool {
        guard let row = deviceGridRow(id), !row.isSelf,
              let wake = (values["deviceGridWakes"] as? [String: [String: Bool]])?[id] else { return false }
        return wake["canWake"] == true && wake["waking"] != true
    }

    func deviceGridShare(for id: String) -> (action: MdDeviceGridShareAction, enabled: Bool)? {
        guard let local = values["deviceGridLocal"] as? [String: Any],
              let localID = local["id"] as? String,
              let method = local["verificationMethod"] as? String,
              let hasCode = local["hasTemporaryCode"] as? Bool else { return nil }
        let ready = !localID.isEmpty &&
            localID.filter { !$0.isWhitespace } == id.filter { !$0.isWhitespace }
        return method == "use-permanent-password" ? (.copyId, ready) : (.share, ready && hasCode)
    }

    func hasDeviceGridTool(_ tool: MdDeviceGridTool, for id: String) -> Bool {
        (values["deviceGridTools"] as? [String: [String]])?[id]?.contains(tool.rawValue) == true
    }
}

@available(macOS 11, *)
@MainActor
private final class MdSwiftBridgeStore: ObservableObject {
    static let shared = MdSwiftBridgeStore()

    @Published private(set) var peers: [String: MdBridgePeer] = [:]
    @Published private(set) var favoriteIDs: [String] = []
    @Published private(set) var statuses: [String: Bool] = [:]
    @Published private(set) var rendezvousOnline = false

    private let bridge = MdBridge.shared
    private let pages = NSHashTable<MdSwiftPage>.weakObjects()
    private let reads = DispatchQueue(label: "mydesk.swiftui.peers", qos: .userInitiated)
    private var timer: Timer?
    private var visibleIDs: [String] = []
    private var nextID = 0
    private var lastBatch: TimeInterval = -.infinity

    private init() {}

    func attach(_ page: MdSwiftPage) {
        guard !pages.contains(page) else { return }
        pages.add(page)
        if timer == nil {
            do {
                try start()
            } catch {
                pages.remove(page)
                reportFailure(error, to: [page])
                return
            }
        }
        if page.tracksPeers {
            readPeers()
            page.send("reloadLocal")
        }
    }

    func detach(_ page: MdSwiftPage) {
        pages.remove(page)
        guard pages.count == 0, let timer = timer else { return }
        timer.invalidate()
        self.timer = nil
        bridge.onEvent = nil
        visibleIDs = []
        nextID = 0
        if !statuses.isEmpty { statuses = [:] }
    }

    private func start() throws {
        setOnline(try bridge.onlineState().online)
        bridge.onEvent = { [weak self] event in
            guard let self = self else { return }
            switch event {
            case .peersChanged:
                let lists = self.pages.allObjects.filter { $0.tracksPeers }
                guard !lists.isEmpty else { return }
                self.readPeers()
                for page in lists { page.send("reloadLocal") }
            case let .onlineState(_, online):
                self.setOnline(online)
            case let .peersOnline(onlines, offlines, error):
                guard error == nil, self.rendezvousOnline else { return }
                var statuses = self.statuses
                for id in onlines { statuses[id] = true }
                for id in offlines { statuses[id] = false }
                if statuses != self.statuses { self.statuses = statuses }
            default:
                break
            }
        }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in self?.queryVisible() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func readPeers() {
        guard let timer = timer else { return }
        // The poll this read belongs to (a later stop/start makes it stale).
        let token = ObjectIdentifier(timer)
        reads.async { [weak self, bridge] in
            do {
                let snapshot = try bridge.peers()
                var peers: [String: MdBridgePeer] = [:]
                for peer in snapshot.favorites { peers[peer.id] = peer }
                for peer in snapshot.recent { peers[peer.id] = peer }
                let result = peers
                let favoriteIDs = snapshot.favorites.map { $0.id }
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, let timer = self.timer,
                          ObjectIdentifier(timer) == token else { return }
                    if self.peers != result { self.peers = result }
                    if self.favoriteIDs != favoriteIDs { self.favoriteIDs = favoriteIDs }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, let timer = self.timer,
                          ObjectIdentifier(timer) == token else { return }
                    self.reportFailure(error, to: self.pages.allObjects)
                }
            }
        }
    }

    private func reportFailure(_ error: Error, to affected: [MdSwiftPage]) {
        // A page can attach while the shell is applying a Flutter update.
        DispatchQueue.main.async {
            for page in affected where page.superview != nil {
                page.shell?.bridgeFailed(error)
            }
        }
    }

    private func setOnline(_ online: Bool) {
        guard rendezvousOnline != online else { return }
        rendezvousOnline = online
        if !online { statuses = [:] }
    }

    private func queryVisible() {
        let now = ProcessInfo.processInfo.systemUptime
        guard timer != nil, rendezvousOnline, now - lastBatch >= 0.5 else { return }
        var ids: Set<String> = []
        for page in pages.allObjects where page.tracksPeers {
            guard let window = page.window, window.isVisible, !window.isMiniaturized else { continue }
            ids.formUnion(page.visibleIDs)
        }
        let sorted = ids.sorted()
        if visibleIDs != sorted {
            visibleIDs = sorted
            nextID = 0
        }
        guard !visibleIDs.isEmpty else { return }
        let batch = Array(visibleIDs.dropFirst(nextID).prefix(20))
        nextID = (nextID + batch.count) % visibleIDs.count
        lastBatch = now
        do {
            try bridge.queryOnlines(batch)
        } catch {
            NSLog("MyDesk SwiftUI online query: %@", String(describing: error))
        }
    }
}

@available(macOS 11, *)
private struct MdVisibleDevices: PreferenceKey {
    static var defaultValue: Set<String> { [] }

    static func reduce(value: inout Set<String>, nextValue: () -> Set<String>) {
        value.formUnion(nextValue())
    }
}

@available(macOS 11, *)
private struct MdSwiftDevicesGrid: View {
    @ObservedObject var page: MdSwiftPageState
    @ObservedObject var store: MdSwiftBridgeStore
    let send: (String, Any?) -> Void
    let setVisible: (Set<String>) -> Void
    let cancelPendingAction: () -> Void
    let share: (String, MdDeviceGridShareAction) -> Void
    let openTool: (String, MdDeviceGridTool) -> Void
    let wakeDevice: (String) -> Void
    let addDevice: () -> Void
    let canManageSessions: () -> Bool
    let openIncomingSessions: () -> Void
    let disconnectIncomingSessions: (String, [Int]) -> Bool
    @State private var toolsPeer: String? = nil
    @State private var sessions: [MdHomeRemoteSession] = []
    @State private var sessionActionPending = false

    private let coordinateSpace = "mdDeviceGrid"
    private let sessionUpdates = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    private var title: String { page.values["deviceGridTitle"] as? String ?? "" }
    private var language: MdDeviceGridLanguage { MdDeviceGridLanguage(title) }
    private var labels: [String: String] { page.values["swiftUI"] as? [String: String] ?? [:] }

    var body: some View {
        let desktops = page.deviceGridRows(in: "computer")
        let mobiles = page.deviceGridRows(in: "mobile")
        let ownDevice = (desktops + mobiles).first(where: \.isSelf)
        let hasAccount = page.values["deviceGridAccount"] as? Bool == true
        let wakes = page.values["deviceGridWakes"] as? [String: [String: Bool]] ?? [:]
        let isWaking = wakes.values.contains { $0["waking"] == true }
        let incomingState = page.values["deviceGridIncoming"] as? [String: Any]
        let incoming = incomingState.flatMap(MdHomeIncomingSessions.init)
        let incomingSummary = incoming == nil ? incomingState?["subtitle"] as? String : nil
        let menuRow = toolsPeer.flatMap { menuTarget($0) }
        GeometryReader { viewport in
            let width = max(0, viewport.size.width - 80)
            let count = width >= 760 ? 3 : (width >= 490 ? 2 : 1)
            let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 20, alignment: .top),
                                count: count)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    heading
                    if !sessions.isEmpty || incoming != nil || incomingSummary != nil {
                        MdSwiftHomeSessions(
                            language: language, outgoing: sessions, incoming: incoming,
                            incomingSummary: incomingSummary,
                            localName: ownDevice?.data["name"] as? String,
                            busy: sessionActionPending, openIncoming: openIncomingSessions,
                            showWindow: { runSessions([$0], action: "select") },
                            disconnect: { runSessions([$0], action: "close") },
                            disconnectIncoming: { id in
                                guard let incoming = incoming, toolsPeer == nil, !sessionActionPending else { return }
                                _ = disconnectIncomingSessions(incoming.instance, [id])
                            },
                            disconnectAll: {
                                guard toolsPeer == nil, !sessionActionPending, canManageSessions() else { return }
                                if let incoming = incoming,
                                   !disconnectIncomingSessions(incoming.instance, incoming.rows.map(\.id)) { return }
                                runSessions(sessions, action: "close")
                            }
                        )
                    }
                    if page.deviceGroups.isEmpty {
                        empty
                    }
                    VStack(alignment: .leading, spacing: 20) {
                        expandGroup("computer")
                        if desktops.contains(where: { !$0.isSelf }) {
                            LazyVGrid(columns: columns, spacing: 20) {
                                ForEach(desktops.filter { !$0.isSelf }) { row in
                                    device(row, height: 200, viewportHeight: viewport.size.height, wake: wakes[row.id])
                                }
                            }
                        }
                        expandGroup("mobile")
                        if ownDevice != nil || !mobiles.isEmpty || hasAccount {
                            LazyVGrid(columns: columns, spacing: 20) {
                                if let ownDevice = ownDevice { localDevice(ownDevice) }
                                ForEach(mobiles.filter { !$0.isSelf }) { row in
                                        device(row, height: 120, viewportHeight: viewport.size.height,
                                               wake: wakes[row.id], useWakePreview: isWaking)
                                }
                                if hasAccount { addTile }
                            }
                        }
                    }
                }
                .padding(.top, 12).padding(.bottom, 11).padding(.horizontal, 40)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .coordinateSpace(name: coordinateSpace)
            .accessibilityHidden(menuRow != nil)
            .disabled(menuRow != nil)
            .allowsHitTesting(menuRow == nil)
            .onPreferenceChange(MdVisibleDevices.self) { ids in
                setVisible(ids)
                if let peer = toolsPeer, !ids.contains(peer) { toolsPeer = nil }
            }
            .overlayPreferenceValue(MdDeviceGridToolsAnchor.self) { anchor in
                if let anchor = anchor, let row = menuRow {
                    deviceMenu(anchor, row: row)
                }
            }
        }
        .onChange(of: page.values["deviceGridBlocked"] as? Bool == true) { blocked in
            if blocked { toolsPeer = nil }
        }
        .onAppear(perform: updateSessions)
        .onReceive(sessionUpdates) { _ in updateSessions() }
        .background(Color(MdHomeStyle.background))
        .ignoresSafeArea()
    }

    private var heading: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).font(.system(size: 24, weight: .bold)).foregroundColor(Color(MdHomeStyle.ink))
                .fixedSize()
            Text(language.text("点画面直接进入，右下角是更多工具", "點畫面直接進入，右下角是更多工具",
                               "Click the preview to connect. More tools are in the lower right."))
                .font(.system(size: 14)).foregroundColor(Color(MdHomeStyle.secondary))
        }
        .frame(height: 29, alignment: .leading)
    }

    private var empty: some View {
        let copy = page.values["empty"] as? [String: String] ?? [:]
        return VStack(alignment: .leading, spacing: 6) {
            Text(copy["title"] ?? "").font(.system(size: 14, weight: .semibold))
            Text(copy["hint"] ?? "").font(.system(size: 13))
        }
        .foregroundColor(Color(MdHomeStyle.secondary))
    }

    @ViewBuilder
    private func expandGroup(_ id: String) -> some View {
        if let group = page.deviceGroup(id), group["open"] as? Bool == false,
           let label = group["label"] as? String {
            Button(action: {
                guard page.deviceGroup(id)?["open"] as? Bool == false else { return }
                actions("group", id)
            }) {
                Label(label, systemImage: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Color(MdHomeStyle.ink))
                    .padding(.horizontal, 14).frame(height: 36)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(MdHomeStyle.surface)))
            }
            .buttonStyle(PlainButtonStyle())
            .accessibilityLabel(Text(language.text("展开\(label)", "展開\(label)", "Expand \(label)")))
        }
    }

    private func device(_ row: MdSwiftDeviceRow, height: CGFloat, viewportHeight: CGFloat,
                        wake: [String: Bool]?, useWakePreview: Bool = false) -> some View {
        let peer = store.peers[row.id]
        let name = displayName(row, peer: peer)
        let waking = !row.isSelf && wake?["waking"] == true
        let online = !waking && isOnline(row)
        let connect = isConnectable(row)
        let openLabel = row.data["tooltip"] as? String ?? ""
        let menu = rowMenu(row)
        let previewLabel = connect ? "\(labels["connect"] ?? "") \(name)" : name
        let canWake = !row.isSelf && !online && wake?["canWake"] == true
        let wakingTitle = language.text("正在开机", "正在開機", "Waking up")
        return VStack(spacing: 8) {
            ZStack {
                Button(action: { rowAction(connect ? "connect" : "open", row.id) }) {
                    preview(row, platform: peer?.platform, height: height, online: online,
                            useWakePreview: useWakePreview)
                }
                .buttonStyle(PlainButtonStyle()).disabled(waking)
                .accessibilityLabel(Text(previewLabel))
                if canWake || waking {
                    let powerTitle = language.text("远程开机", "遠端開機", "Wake up")
                    let title = waking ? wakingTitle : powerTitle
                    MdDeviceGridWakeControl(waking: waking, title: "\(title) · \(name)") {
                        guard toolsPeer == nil else { return }
                        wakeDevice(row.id)
                    }
                }
            }
            HStack(spacing: 10) {
                Circle().fill(Color(online ? MdHomeStyle.green : MdHomeStyle.offline))
                    .frame(width: 8, height: 8).accessibilityHidden(true)
                Button(name) { rowAction("open", row.id) }.buttonStyle(PlainButtonStyle())
                    .font(.system(size: 14, weight: online ? .bold : .medium))
                    .foregroundColor(Color(height == 120 && !online ? MdHomeStyle.secondary : MdHomeStyle.ink))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(waking ? wakingTitle : labels[online ? "online" : "offline"] ?? "").font(.system(size: 13))
                    .foregroundColor(Color(MdHomeStyle.secondary)).lineLimit(1)
                if !menu.isEmpty { toolsButton(row.id, name: name) }
            }
            .padding(.horizontal, 6).padding(.top, 2).padding(.bottom, 4)
            .frame(height: 38)
        }
        .padding(10)
        .background(MdHomeStyle.cardBackground)
        .contextMenu {
            if let connectTitle = labels["connect"] {
                Button(connectTitle) { rowAction("connect", row.id) }.disabled(!connect)
            }
            Button(openLabel) { rowAction("info", row.id) }
            ForEach(["fileTransfer", "refresh", "rename", "os-password", "fav", "copy", "delete"], id: \.self) { action in
                if let item = menu[action] {
                    if action == "delete" { Divider() }
                    Button(item) { rowAction("menu", row.id, item: action) }
                        .disabled(action == "fileTransfer" && !connect)
                }
            }
            if connect {
                let tools = MdDeviceGridTool.allCases.filter { page.hasDeviceGridTool($0, for: row.id) }
                if !tools.isEmpty { Divider() }
                ForEach(tools, id: \.self) { tool in
                    Button(tool.title(language)) { runTool(tool, for: row.id) }
                }
            }
        }
        .background(GeometryReader { geometry in
            let frame = geometry.frame(in: .named(coordinateSpace))
            let visible = frame.maxY > 0 && frame.minY < viewportHeight
            Color.clear.preference(key: MdVisibleDevices.self, value: visible ? [row.id] : [])
        })
    }

    private func actions(_ id: String, _ value: Any?) {
        guard toolsPeer == nil, page.values["deviceGridBlocked"] as? Bool != true else { return }
        cancelPendingAction()
        (page.allDevicesActions?.send ?? send)(id, value)
    }

    private func rowAction(_ action: String, _ id: String, item: String? = nil) {
        guard let row = page.deviceGridRow(id) else { return }
        if action == "open" && row.isSelf { return }
        if action == "connect" && !isConnectable(row) { return }
        if let item = item {
            guard rowMenu(row)[item] != nil, item != "fileTransfer" || isConnectable(row) else { return }
            actions(action, [id, item])
        } else {
            actions(action, id)
        }
    }

    private func rowMenu(_ row: MdSwiftDeviceRow) -> [String: String] {
        row.data["menu"] as? [String: String] ?? [:]
    }

    private func isOnline(_ row: MdSwiftDeviceRow) -> Bool {
        if page.values["useReportedPresence"] as? Bool == true { return row.data["online"] as? Bool == true }
        return store.statuses[row.id] ?? store.peers[row.id]?.online ?? (row.data["canConnect"] as? Bool == true)
    }

    private func isConnectable(_ row: MdSwiftDeviceRow) -> Bool {
        let wake = (page.values["deviceGridWakes"] as? [String: [String: Bool]])?[row.id]
        return !row.isSelf && row.data["canConnect"] as? Bool == true &&
            wake?["waking"] != true && isOnline(row)
    }

    private func menuTarget(_ id: String) -> MdSwiftDeviceRow? {
        guard page.values["deviceGridBlocked"] as? Bool != true,
              let row = page.deviceGridRow(id), !row.isSelf, !rowMenu(row).isEmpty else { return nil }
        return row
    }

    private func displayName(_ row: MdSwiftDeviceRow, peer: MdBridgePeer?) -> String {
        if let peer = peer, row.data["useLocalName"] as? Bool == true {
            if !peer.alias.isEmpty { return peer.alias }
            if let hostname = peer.hostname, !hostname.isEmpty { return hostname }
            return row.id
        }
        return row.data["name"] as? String ?? row.id
    }

    private func preview(_ row: MdSwiftDeviceRow, platform: String?, height: CGFloat, online: Bool,
                         useWakePreview: Bool) -> some View {
        let symbol = row.data["symbol"] as? String ?? "desktopcomputer"
        let artwork: MdDeviceGridPreview
        switch (height, online, platform?.lowercased() ?? "", symbol) {
        case (120, _, _, _): artwork = .phone(online: online, useWakeBorder: useWakePreview)
        case (_, false, _, _): artwork = .offlineDesktop
        case (_, _, "linux", _), (_, _, "mac os", _), (_, _, _, "apple.logo"), (_, _, _, "laptopcomputer"):
            artwork = .document
        default: artwork = .terminal
        }
        return artwork.frame(height: height).contentShape(RoundedRectangle(cornerRadius: 10))
    }

    private func toolsButton(_ id: String, name: String) -> some View {
        let title = language.text("设备菜单", "裝置選單", "Device menu")
        return Button(action: {
            guard toolsPeer == nil, menuTarget(id) != nil else { return }
            cancelPendingAction()
            toolsPeer = id
        }) {
            Image(systemName: "ellipsis").font(.system(size: 16, weight: .semibold))
                .foregroundColor(Color(MdHomeStyle.secondary))
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(MdHomeStyle.background)))
        }
        .buttonStyle(PlainButtonStyle()).help(title).accessibilityLabel(Text("\(name) · \(title)"))
        .anchorPreference(key: MdDeviceGridToolsAnchor.self, value: .bounds) { toolsPeer == id ? $0 : nil }
    }

    private func menuSections(for row: MdSwiftDeviceRow) -> [MdDeviceGridMenuSection] {
        let menu = rowMenu(row)
        let canConnect = isConnectable(row)
        func items(_ actions: [String]) -> [MdDeviceGridMenuItem] {
            actions.compactMap { action in
                menu[action].map { MdDeviceGridMenuItem(action: .menu(action), title: $0) }
            }
        }
        func tools(_ tools: [MdDeviceGridTool]) -> [MdDeviceGridMenuItem] {
            guard canConnect else { return [] }
            return tools.compactMap { tool in
                guard page.hasDeviceGridTool(tool, for: row.id) else { return nil }
                return MdDeviceGridMenuItem(action: .tool(tool), title: tool.title(language))
            }
        }
        let primary = (canConnect ? items(["fileTransfer"]) : []) + tools([.viewOnly, .terminal, .portForward])
        if !primary.isEmpty {
            return [MdDeviceGridMenuSection(title: nil, items: primary)]
        }
        return [
            MdDeviceGridMenuSection(title: language.text("工具", "工具", "Tools"),
                                    items: tools([.terminalAdmin, .viewCamera])),
            MdDeviceGridMenuSection(title: language.text("电源", "電源", "Power"),
                                    items: tools([.restart, .shutdown])),
            MdDeviceGridMenuSection(title: language.text("这台设备", "這台裝置", "This device"),
                                    items: items(["rename", "info", "os-password", "fav", "copy"])),
            MdDeviceGridMenuSection(title: nil, items: items(["delete"])),
        ].filter { !$0.items.isEmpty }
    }

    private func deviceMenu(_ anchor: Anchor<CGRect>, row: MdSwiftDeviceRow) -> some View {
        let sections = menuSections(for: row)
        let contentHeight = sections.reduce(CGFloat(12)) { $0 + $1.height }
            + CGFloat(max(0, sections.count - 1))
        return GeometryReader { geometry in
            let button = geometry[anchor]
            let size = geometry.size
            let margin: CGFloat = 8
            let width = min(202, size.width - 2 * margin)
            let height = min(contentHeight, size.height - 2 * margin)
            if width > 0 && height > 0 && button.maxY > 0 && button.minY < size.height {
                let x = max(margin, min(size.width - width - margin, button.maxX + 8 - width))
                let below = button.maxY + 10
                let above = button.minY - 10 - height
                let y = max(margin, min(size.height - height - margin,
                                        below + height <= size.height - margin ? below : above))
                ZStack(alignment: .topLeading) {
                    Button(action: { toolsPeer = nil }) {
                        Color.clear.contentShape(Rectangle())
                    }
                    .buttonStyle(PlainButtonStyle()).keyboardShortcut(.cancelAction).accessibilityHidden(true)
                    ScrollView {
                        deviceMenuContent(sections, peerID: row.id)
                    }
                    .frame(width: width, height: height)
                    .background(Color(MdHomeStyle.surface))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .shadow(color: Color(MdPalette.rgb(0x141E19, 0.2)), radius: 16, y: 12)
                    .offset(x: x, y: y)
                    .accessibilityElement(children: .contain)
                    .accessibilityAction(.escape) { toolsPeer = nil }
                }
                .onDisappear { if toolsPeer == row.id { toolsPeer = nil } }
            }
        }
    }

    private func deviceMenuContent(_ sections: [MdDeviceGridMenuSection], peerID: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(sections.indices, id: \.self) { index in
                let section = sections[index]
                if index > 0 {
                    Rectangle().fill(Color(MdHomeStyle.cardBorder)).frame(height: 1)
                        .accessibilityHidden(true)
                }
                if let title = section.title {
                    Text(title).font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Color(MdHomeStyle.muted))
                        .padding(.horizontal, 12).frame(height: 24, alignment: .bottomLeading)
                        .accessibilityAddTraits(.isHeader)
                }
                ForEach(section.items) { item in
                    MdDeviceGridMenuRow(item: item) { selectMenuItem(item.action, for: peerID) }
                }
            }
        }
        .padding(6)
    }

    private func selectMenuItem(_ action: MdDeviceGridMenuAction, for id: String) {
        guard toolsPeer == id else { return }
        toolsPeer = nil
        guard let row = menuTarget(id) else { return }
        switch action {
        case .menu(let item):
            rowAction("menu", id, item: item)
        case .tool(let tool):
            runTool(tool, for: row.id)
        }
    }

    private func runTool(_ tool: MdDeviceGridTool, for id: String) {
        guard toolsPeer == nil, page.values["deviceGridBlocked"] as? Bool != true,
              let row = page.deviceGridRow(id),
              isConnectable(row), page.hasDeviceGridTool(tool, for: id) else { return }
        openTool(id, tool)
    }

    private func updateSessions() {
        let current = MdRemoteChrome.homeSessions()
        if current != sessions { sessions = current }
    }

    private func runSessions(_ targets: [MdHomeRemoteSession], action: String) {
        guard !targets.isEmpty, toolsPeer == nil, !sessionActionPending, canManageSessions() else { return }
        cancelPendingAction()
        sessionActionPending = true
        MdRemoteChrome.runHomeSessionAction(action, on: targets[...], allowed: canManageSessions) {
            sessionActionPending = false
            updateSessions()
        }
    }

    private func localDevice(_ row: MdSwiftDeviceRow) -> some View {
        let sharing = page.deviceGridShare(for: row.id)
        let copy = sharing?.action == .share
            ? language.text("复制并分享", "複製並分享", "Copy and share")
            : language.text("复制 ID", "複製 ID", "Copy ID")
        let canCopyID = page.values["deviceGridLocal"] == nil && rowMenu(row)["copy"] != nil
        return VStack(spacing: 8) {
            VStack(alignment: .leading) {
                Text(language.text("本机，别人可以用这些连你", "本機，別人可以用這些連線到你",
                                   "Use these details to connect to this device"))
                    .font(.system(size: 13, weight: .bold)).foregroundColor(Color(MdHomeStyle.deepGreen))
                Spacer(minLength: 6)
                HStack(alignment: .top, spacing: 28) {
                    credential(language.text("设备 ID", "裝置 ID", "Device ID"), formattedID(row.id))
                    credential(language.text("验证码", "驗證碼", "Verification code"), "••••••", tracking: 4)
                        .accessibilityLabel(Text(language.text("验证码已隐藏", "驗證碼已隱藏", "Verification code hidden")))
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 120)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(MdHomeStyle.mint)))
            HStack(spacing: 10) {
                Button(row.data["name"] as? String ?? row.id) { rowAction("info", row.id) }
                    .buttonStyle(PlainButtonStyle()).font(.system(size: 14)).lineLimit(1)
                Spacer(minLength: 0)
                Button(action: {
                    guard toolsPeer == nil, page.deviceGridRow(row.id)?.isSelf == true else { return }
                    if let sharing = sharing {
                        share(row.id, sharing.action)
                    } else if page.values["deviceGridLocal"] == nil {
                        rowAction("menu", row.id, item: "copy")
                    }
                }) {
                    Text(copy).font(.system(size: 14)).padding(.horizontal, 12).frame(height: 30)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(MdHomeStyle.background)))
                }
                .buttonStyle(PlainButtonStyle()).fixedSize()
                .disabled(!(sharing?.enabled ?? canCopyID))
            }
            .foregroundColor(Color(MdHomeStyle.ink)).padding(.horizontal, 6).frame(height: 38)
        }
        .padding(10)
        .background(MdHomeStyle.cardBackground)
    }

    private func credential(_ label: String, _ value: String, tracking: CGFloat = 0) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label).font(.system(size: 12)).foregroundColor(Color(MdHomeStyle.credentialLabel)).frame(height: 16)
            Text(value).font(.system(size: 20, weight: .bold)).foregroundColor(Color(MdHomeStyle.ink))
                .tracking(tracking).lineLimit(1).minimumScaleFactor(0.75).frame(height: 27)
        }
    }

    private func formattedID(_ id: String) -> String {
        let digits = Array(id)
        guard digits.allSatisfy(\.isNumber) else { return id }
        return stride(from: 0, to: digits.count, by: 3)
            .map { String(digits[$0..<min($0 + 3, digits.count)]) }.joined(separator: " ")
    }

    private var addTile: some View {
        Button(action: { if toolsPeer == nil { addDevice() } }) {
            VStack(spacing: 8) {
                Image(systemName: "plus").font(.system(size: 17)).accessibilityHidden(true)
                Text(language.text("在另一台电脑上登录同一账号", "在另一台電腦上登入同一帳號",
                                   "Sign in to the same account on another computer"))
                    .font(.system(size: 14)).multilineTextAlignment(.center)
            }
            .foregroundColor(Color(MdHomeStyle.secondary))
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity).frame(height: 172)
            .contentShape(RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color(MdHomeStyle.dashed),
                                                                     style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])))
        }
        .buttonStyle(PlainButtonStyle())
    }
}

private struct MdHomeRemoteSession: Identifiable, Equatable {
    let id: String
    let window: ObjectIdentifier
    let name: String
    let connectedAt: Date?
}

private struct MdHomeIncomingSession: Identifiable {
    let id: Int
    let name: String
    let connectedAt: Date?

    init?(_ row: [String: Any]) {
        guard let id = row["id"] as? Int, let name = row["name"] as? String else { return nil }
        self.id = id
        self.name = name
        self.connectedAt = (row["connectedAt"] as? NSNumber).map {
            Date(timeIntervalSince1970: $0.doubleValue / 1000)
        }
    }
}

private struct MdHomeIncomingSessions {
    let instance: String
    let rows: [MdHomeIncomingSession]
    let busy: Bool
    let notice: String?

    init?(_ state: [String: Any]) {
        guard let instance = state["instance"] as? String,
              let rows = state["sessions"] as? [[String: Any]], !rows.isEmpty else { return nil }
        self.instance = instance
        self.rows = rows.compactMap(MdHomeIncomingSession.init)
        self.busy = state["busy"] as? Bool == true
        self.notice = state["notice"] as? String
    }
}

@available(macOS 11, *)
private extension MdRemoteChrome {
    static func homeSessions() -> [MdHomeRemoteSession] {
        var seen = Set<String>()
        return NSApp.windows.sorted { $0.windowNumber < $1.windowNumber }.flatMap { window -> [MdHomeRemoteSession] in
            guard let chrome = Self.chrome(in: window), !chrome.closing else { return [] }
            let owner = ObjectIdentifier(window)
            return chrome.rows.compactMap { tab in
                guard tab.ready, seen.insert(tab.id).inserted else { return nil }
                return MdHomeRemoteSession(id: tab.id, window: owner, name: tab.name, connectedAt: tab.connectedAt)
            }
        }
    }

    static func runHomeSessionAction(_ action: String, on sessions: ArraySlice<MdHomeRemoteSession>,
                                     allowed: @escaping () -> Bool, completed: @escaping () -> Void) {
        for index in sessions.indices {
            guard allowed() else { break }
            let target = sessions[index]
            guard let window = NSApp.windows.first(where: { ObjectIdentifier($0) == target.window }),
                  let chrome = Self.chrome(in: window), !chrome.closing, !chrome.sheetBeginning,
                  window.attachedSheet == nil, chrome.sessionDialog == nil, chrome.pending == nil,
                  chrome.rows.contains(where: { $0.id == target.id && $0.ready }) else { continue }
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            guard chrome.canUseCanvas else { continue }
            chrome.channel.invokeMethod("action", arguments: ["action": action, "sessionID": target.id]) { _ in
                DispatchQueue.main.async {
                    runHomeSessionAction(action, on: sessions.suffix(from: index + 1),
                                         allowed: allowed, completed: completed)
                }
            }
            return
        }
        completed()
    }
}

@available(macOS 11, *)
private struct MdSwiftHomeSessions: View {
    let language: MdDeviceGridLanguage
    let outgoing: [MdHomeRemoteSession]
    let incoming: MdHomeIncomingSessions?
    let incomingSummary: String?
    let localName: String?
    let busy: Bool
    let openIncoming: () -> Void
    let showWindow: (MdHomeRemoteSession) -> Void
    let disconnect: (MdHomeRemoteSession) -> Void
    let disconnectIncoming: (Int) -> Void
    let disconnectAll: () -> Void

    @State private var now = Date()
    private let ticks = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            header
            ForEach(outgoing) { session in
                divider
                outgoingRow(session)
            }
            ForEach(incoming?.rows ?? []) { session in
                divider
                let close = language.text("断开", "中斷", "Disconnect")
                incomingRow(connectedLabel(since: session.connectedAt, controller: session.name)) {
                    action(close, destructive: true, enabled: incoming?.busy != true) { disconnectIncoming(session.id) }
                        .accessibilityLabel(Text("\(close) · \(session.name)"))
                }
            }
            if let summary = incomingSummary {
                divider
                incomingRow(summary) {
                    action(language.text("管理连接", "管理連線", "Manage connections"), perform: openIncoming)
                }
            }
            if let notice = incoming?.notice {
                Text(notice).font(.system(size: 12)).foregroundColor(Color(MdHomeStyle.danger))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 10)
            }
        }
        .padding(.horizontal, 21).padding(.vertical, 13)
        .background(MdHomeStyle.cardBackground)
        .onReceive(ticks) { now = $0 }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "display")
                .font(.system(size: 16, weight: .medium))
                .overlay(Image(systemName: "checkmark").font(.system(size: 6, weight: .semibold)).offset(y: -1))
                .foregroundColor(Color(MdPalette.color(0x16825D, 0x4CC38A)))
                .frame(width: 32, height: 32)
                .background(Circle().fill(Color(MdHomeStyle.mint)))
                .accessibilityHidden(true)
            Text(language.text("正在远控", "正在遠端控制", "Active remote sessions"))
                .font(.system(size: 15, weight: .bold)).foregroundColor(Color(MdHomeStyle.ink))
                .accessibilityAddTraits(.isHeader)
            if sessionCount > 0 {
                Text(countLabel).font(.system(size: 13)).foregroundColor(Color(MdHomeStyle.muted))
            }
            Spacer(minLength: 0)
            if sessionCount > 0 {
                let label = incomingSummary == nil
                    ? language.text("全部断开", "全部中斷", "Disconnect all")
                    : language.text("断开主控连接", "中斷主控連線", "Disconnect outgoing")
                action(label, destructive: true, enabled: incoming?.busy != true, perform: disconnectAll)
            }
        }
        .frame(height: 32)
    }

    private var sessionCount: Int { outgoing.count + (incoming?.rows.count ?? 0) }

    private var countLabel: String {
        let count = sessionCount
        return language.text("\(count) 个连接", "\(count) 個連線", count == 1 ? "1 connection" : "\(count) connections")
    }

    private var divider: some View {
        Rectangle().fill(Color(MdHomeStyle.divider)).frame(height: 1)
            .padding(.vertical, 10).accessibilityHidden(true)
    }

    private func outgoingRow(_ session: MdHomeRemoteSession) -> some View {
        let show = language.text("回到窗口", "回到視窗", "Return to window")
        let close = language.text("断开", "中斷", "Disconnect")
        return HStack(spacing: 12) {
            thumbnail(incoming: false)
            details(session.name, subtitle: connectedLabel(since: session.connectedAt)) {
                tag(language.text("远程控制", "遠端控制", "Remote desktop"), MdHomeStyle.deepGreen, MdHomeStyle.mint)
            }
            HStack(spacing: 8) {
                action(show) { showWindow(session) }.accessibilityLabel(Text("\(show) · \(session.name)"))
                action(close, destructive: true) { disconnect(session) }
                    .accessibilityLabel(Text("\(close) · \(session.name)"))
            }
        }
        .frame(height: 38)
    }

    private func incomingRow<Trailing: View>(_ subtitle: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        let local = language.text("本机", "本機", "This device")
        return HStack(spacing: 12) {
            thumbnail(incoming: true)
            details(localName ?? local, subtitle: subtitle) {
                if localName != nil { tag(local, MdHomeStyle.secondary, MdHomeStyle.track) }
                tag(language.text("被控中", "被控制中", "Incoming"),
                    MdPalette.color(0xA86A12, 0xE0A84A), MdPalette.color(0xFBF0DC, 0x3A2E17))
            }
            trailing()
        }
        .frame(height: 38)
    }

    private func details<Tags: View>(_ name: String, subtitle: String, @ViewBuilder tags: () -> Tags) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(name).font(.system(size: 14, weight: .bold)).foregroundColor(Color(MdHomeStyle.ink)).lineLimit(1)
                tags()
            }
            .frame(height: 17)
            Text(subtitle).font(.system(size: 12).monospacedDigit())
                .foregroundColor(Color(MdHomeStyle.secondary)).lineLimit(1).frame(height: 14)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tag(_ text: String, _ foreground: NSColor, _ background: NSColor) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundColor(Color(foreground))
            .lineLimit(1).padding(.horizontal, 7).frame(height: 17)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(background)))
    }

    private func thumbnail(incoming: Bool) -> some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(Color(incoming ? MdHomeStyle.mint : MdPalette.rgb(0x2B5F8A)))
            .overlay(RoundedRectangle(cornerRadius: 2)
                .fill(Color(incoming ? MdHomeStyle.green : MdPalette.rgb(0x1E1E1E)))
                .frame(width: 33, height: 21))
            .frame(width: 60, height: 38).accessibilityHidden(true)
    }

    private func action(_ label: String, destructive: Bool = false, enabled: Bool = true,
                        perform: @escaping () -> Void) -> some View {
        let disabled = busy || !enabled
        return Button(action: perform) {
            Text(label).font(.system(size: 12, weight: .bold))
                .foregroundColor(Color(destructive ? MdHomeStyle.danger : MdHomeStyle.ink))
                .lineLimit(1).padding(.horizontal, 10).frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 8)
                    .fill(Color(destructive ? MdHomeStyle.dangerBackground : MdHomeStyle.background)))
        }
        .buttonStyle(PlainButtonStyle()).disabled(disabled).opacity(disabled ? 0.55 : 1)
    }

    private func connectedLabel(since: Date?, controller: String? = nil) -> String {
        guard let since = since else {
            let label = language.text("已连接", "已連線", "Connected")
            return controller.map { "\($0) · \(label)" } ?? label
        }
        let total = max(0, Int(now.timeIntervalSince(since)))
        let time = String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
        if let controller = controller {
            return language.text("\(controller) 正在远控，已连接 \(time)", "\(controller) 正在遠端控制，已連線 \(time)",
                                 "\(controller) · Connected for \(time)")
        }
        return language.text("本机正在控制，已连接 \(time)", "本機正在控制，已連線 \(time)", "Connected for \(time)")
    }
}

@available(macOS 11, *)
private enum MdDeviceGridPreview: View {
    case terminal, document, offlineDesktop
    case phone(online: Bool, useWakeBorder: Bool)

    var body: some View {
        Group {
            switch self {
            case .terminal:
                desktop(canvas: 0x2B5F8A, surface: 0x1E1E1E, header: 0x2D2D2D, size: CGSize(width: 250, height: 140),
                        top: 24, leading: 34, bars: [
                            (22, 126.5, 4, 0x569CD6), (33, 172.5, 4, 0x9CDCFE), (44, 103.5, 4, 0xCE9178),
                            (55, 149.5, 4, 0xDCDCAA), (66, 87.4, 4, 0x6A9955),
                        ])
            case .document:
                desktop(canvas: 0x6E8F72, surface: 0xFFFFFF, header: 0xE8EAED, size: CGSize(width: 210, height: 126),
                        top: 30, leading: 60, bars: [
                            (22, 133, 6, 0xC9CED6), (34, 171, 34, 0xEEF1F4), (74, 95, 6, 0xC9CED6),
                        ])
            case .offlineDesktop:
                desktop(canvas: 0x4D4C50, surface: 0x808481, header: 0x7C817E, size: CGSize(width: 183, height: 110),
                        top: 40, bars: [
                            (22, 110, 6, 0x717674), (34, 146, 6, 0x787D7B), (46, 82, 6, 0x717674),
                        ])
            case let .phone(online, useWakeBorder):
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(online ? MdHomeStyle.track : MdPalette.color(0x7C807C, 0x313633)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10).fill(Color(MdPalette.rgb(0x5E86B0)))
                            .overlay(RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(Color(useWakeBorder ? MdPalette.rgb(0xB5BBB5) : MdHomeStyle.offline),
                                              lineWidth: 2))
                            .frame(width: 50, height: 88)
                    )
            }
        }
        .accessibilityHidden(true)
    }

    private func desktop(canvas: UInt32, surface: UInt32, header: UInt32, size: CGSize,
                         top: CGFloat, leading: CGFloat? = nil,
                         bars: [(y: CGFloat, width: CGFloat, height: CGFloat, color: UInt32)]) -> some View {
        GeometryReader { viewport in
            let scale = min(1, max(0, viewport.size.width - 20) / size.width)
            let center = (viewport.size.width - size.width * scale) / 2
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10).fill(Color(MdPalette.rgb(canvas)))
                ZStack(alignment: .topLeading) {
                    Color(MdPalette.rgb(surface))
                    Color(MdPalette.rgb(header)).frame(height: 12)
                    ForEach(bars.indices, id: \.self) { i in
                        let bar = bars[i]
                        RoundedRectangle(cornerRadius: leading == nil ? 2 : 0)
                            .fill(Color(MdPalette.rgb(bar.color))).frame(width: bar.width, height: bar.height)
                            .offset(x: 10, y: bar.y)
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .scaleEffect(scale, anchor: .topLeading)
                .offset(x: min(leading ?? center, center), y: top)
            }
        }
    }
}

private enum MdDeviceGridShareAction: String {
    case share, copyId
}

private enum MdDeviceGridTool: String, CaseIterable {
    case viewOnly, terminal, terminalAdmin, portForward, viewCamera, restart, shutdown

    func title(_ language: MdDeviceGridLanguage) -> String {
        switch self {
        case .viewOnly: return language.text("观看模式", "觀看模式", "View-only mode")
        case .terminal: return language.text("远程终端", "遠端終端機", "Remote terminal")
        case .terminalAdmin: return language.text("管理员终端", "系統管理員終端機", "Administrator terminal")
        case .portForward: return language.text("端口映射", "埠對映", "Port forwarding")
        case .viewCamera: return language.text("查看摄像头", "查看攝影機", "View camera")
        case .restart: return language.text("重启", "重新啟動", "Restart")
        case .shutdown: return language.text("关机", "關機", "Shut down")
        }
    }
}

private enum MdDeviceGridMenuAction: Hashable {
    case menu(String), tool(MdDeviceGridTool)
}

private struct MdDeviceGridMenuItem: Identifiable {
    let action: MdDeviceGridMenuAction
    let title: String
    var id: MdDeviceGridMenuAction { action }
}

private struct MdDeviceGridMenuSection {
    let title: String?
    let items: [MdDeviceGridMenuItem]
    var height: CGFloat { CGFloat(items.count) * 36 + (title == nil ? 0 : 24) }
}

@available(macOS 11, *)
private struct MdDeviceGridToolsAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

@available(macOS 11, *)
private struct MdDeviceGridMenuRow: View {
    let item: MdDeviceGridMenuItem
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let ink = item.action == .menu("delete") ? MdHomeStyle.danger : MdHomeStyle.ink
        Button(action: action) {
            Text(item.title).font(.system(size: 14))
                .foregroundColor(Color(ink))
                .lineLimit(1).padding(.horizontal, 12)
                .frame(maxWidth: .infinity, alignment: .leading).frame(height: 36)
                .background(RoundedRectangle(cornerRadius: 8)
                    .fill(hovering ? Color(MdHomeStyle.mint) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle()).onHover { hovering = $0 }
    }
}

@available(macOS 11, *)
private struct MdDeviceGridWakeControl: View {
    let waking: Bool
    let title: String
    let wake: () -> Void

    var body: some View {
        if waking {
            ZStack {
                MdDeviceGridWakeRing()
                disk
            }
            .frame(width: 64, height: 64)
            .accessibilityElement(children: .ignore).accessibilityLabel(Text(title))
        } else {
            Button(action: wake) { disk }
                .buttonStyle(PlainButtonStyle()).help(title).accessibilityLabel(Text(title))
        }
    }

    private var disk: some View {
        Circle().fill(waking ? Color(MdPalette.rgb(0x16825D)) : .white)
            .frame(width: 52, height: 52)
            .overlay(Image(systemName: "power").font(.system(size: 24, weight: .semibold))
                .foregroundColor(waking ? .white : Color(MdPalette.rgb(0x0E5F43))))
            .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
    }
}

@available(macOS 11, *)
private struct MdDeviceGridWakeRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rotating = false

    var body: some View {
        ZStack {
            Circle().strokeBorder(Color.white.opacity(0.25), lineWidth: 3.2)
            Circle().trim(from: 0, to: 0.3)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 3.2, lineCap: .round))
                .padding(1.6).rotationEffect(.degrees(rotating ? 270 : -90))
        }
        .accessibilityHidden(true)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 0.8).repeatForever(autoreverses: false)) { rotating = true }
        }
    }
}

@available(macOS 11, *)
private struct MdSwiftDevicesView: View {
    @ObservedObject var page: MdSwiftPageState
    @ObservedObject var store: MdSwiftBridgeStore
    let send: (String, Any?) -> Void
    let setVisible: (Set<String>) -> Void

    private let coordinateSpace = "mdAllDevicesScroll"

    var body: some View {
        let native = page.allDevicesActions
        let send = native?.send ?? self.send
        GeometryReader { viewport in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let tip = page.values["tip"] as? [String: String] {
                        tipCard(tip, send: send).padding(.bottom, 17)
                    }
                    let groups = page.values["groups"] as? [[String: Any]] ?? []
                    if groups.isEmpty {
                        empty(page.values["empty"] as? [String: String] ?? [:])
                    }
                    ForEach(["computer", "mobile"], id: \.self) { id in
                        if let group = groups.first(where: { $0["id"] as? String == id }) {
                            groupHeader(id, group, send: send).padding(.bottom, 12)
                            if group["open"] as? Bool != false {
                                let rows = group["rows"] as? [[String: Any]] ?? []
                                ForEach(rows.compactMap(MdSwiftDeviceRow.init)) { row in
                                    deviceCard(row, send: send, revision: native?.revision).equatable()
                                        .background(GeometryReader { geometry in
                                            let frame = geometry.frame(in: .named(coordinateSpace))
                                            let visible = frame.maxY > 0 && frame.minY < viewport.size.height
                                            Color.clear.preference(key: MdVisibleDevices.self,
                                                                   value: visible && !row.isSelf ? [row.id] : [])
                                        })
                                        .padding(.bottom, 8)
                                }
                            }
                            Spacer(minLength: 4).frame(height: 4)
                        }
                    }
                }
                .padding(.horizontal, 40)
                .padding(.vertical, 24)
            }
            .coordinateSpace(name: coordinateSpace)
            .onPreferenceChange(MdVisibleDevices.self, perform: setVisible)
        }
    }

    private func deviceCard(_ row: MdSwiftDeviceRow, send: @escaping (String, Any?) -> Void,
                            revision: Int?) -> MdSwiftDeviceCard {
        let peer = store.peers[row.id]
        let dartName = row.data["name"] as? String ?? row.id
        let name: String
        if let peer = peer, row.data["useLocalName"] as? Bool == true {
            let hostname = peer.hostname ?? ""
            name = peer.alias.isEmpty ? (hostname.isEmpty ? row.id : hostname) : peer.alias
        } else {
            name = dartName
        }
        let canConnect = row.data["canConnect"] as? Bool == true
        // SwiftUI's peer query results also update the Flutter peer models.
        let online = page.values["useReportedPresence"] as? Bool == true
            ? row.data["online"] as? Bool == true
            : (row.isSelf ? store.rendezvousOnline : (store.statuses[row.id] ?? peer?.online ?? canConnect))
        let labels = page.values["swiftUI"] as? [String: String] ?? [:]
        return MdSwiftDeviceCard(
            row: row, name: name, online: online, canConnect: canConnect && online,
            labels: labels, send: send, nativeCoreRevision: revision
        )
    }

    private func groupHeader(_ id: String, _ group: [String: Any],
                             send: @escaping (String, Any?) -> Void) -> some View {
        let open = group["open"] as? Bool != false
        return Button(action: { send("group", id) }) {
            HStack(spacing: 6) {
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Color(NSColor(md: 0x747474)))
                    .frame(width: 14)
                    .padding(.horizontal, 6)
                Text(group["label"] as? String ?? "")
                    .fontWeight(.medium)
                    .foregroundColor(Color(MdShellStyle.text))
                Text(String(group["count"] as? Int ?? 0))
                    .foregroundColor(Color(MdShellStyle.textMuted))
                Spacer(minLength: 0)
            }
            .font(.system(size: 14))
            .frame(width: 160, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }

    private func tipCard(_ tip: [String: String], send: @escaping (String, Any?) -> Void) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "info.circle.fill").font(.system(size: 14))
                .foregroundColor(Color(MdPalette.accentText))
                .frame(width: 16, height: 19)
            VStack(alignment: .leading, spacing: 4) {
                Text(tip["title"] ?? "").font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Color(MdShellStyle.text))
                Text(tip["body"] ?? "").font(.system(size: 12.5))
                    .foregroundColor(Color(MdShellStyle.textSecondary))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: { send("tip", nil) }) {
                Image(systemName: "xmark").font(.system(size: 11))
                    .foregroundColor(Color(MdShellStyle.textMuted))
                    .frame(width: 30, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            .help(tip["close"] ?? "")
        }
        .padding(14)
        .padding(.leading, 2)
        .background(mdSwiftCardBackground())
    }

    private func empty(_ strings: [String: String]) -> some View {
        VStack(spacing: 0) {
            mdSwiftDeviceGlyph(strings["symbol"] ?? "macbook.and.iphone", size: 34)
                .foregroundColor(Color(MdShellStyle.textMuted))
                .frame(width: 48, height: 48)
            Text(strings["title"] ?? "").font(.system(size: 15, weight: .semibold))
                .foregroundColor(Color(MdShellStyle.text))
                .frame(height: 20)
                .padding(.top, 12)
            Text(strings["hint"] ?? "").font(.system(size: 12.5))
                .foregroundColor(Color(MdShellStyle.textMuted))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }
}

@available(macOS 11, *)
private struct MdSwiftDeviceRow: Identifiable, Equatable {
    let id: String
    let data: [String: Any]
    var isSelf: Bool { data["self"] as? Bool == true }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && NSDictionary(dictionary: lhs.data).isEqual(to: rhs.data)
    }

    init?(_ data: [String: Any]) {
        guard let id = data["id"] as? String, !id.isEmpty else { return nil }
        self.id = id
        self.data = data
    }
}

@available(macOS 11, *)
private struct MdSwiftDeviceCard: View, Equatable {
    let row: MdSwiftDeviceRow
    let name: String
    let online: Bool
    let canConnect: Bool
    let labels: [String: String]
    let send: (String, Any?) -> Void
    let nativeCoreRevision: Int?

    @State private var hovering = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.name == rhs.name && lhs.online == rhs.online &&
            lhs.canConnect == rhs.canConnect && lhs.labels == rhs.labels &&
            lhs.nativeCoreRevision == rhs.nativeCoreRevision
    }

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color(online ? MdShellStyle.accent : MdShellStyle.offlineTile))
                    if let glyph = MdShellStyle.platformGlyph(row.data["symbol"] as? String ?? "desktopcomputer", size: 14) {
                        Image(nsImage: glyph).renderingMode(.template).foregroundColor(.white)
                    }
                }
                .frame(width: 22, height: 22)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(name).font(.system(size: 14, weight: .medium))
                            .foregroundColor(Color(MdShellStyle.text)).lineLimit(1)
                        if let tag = row.data["tag"] as? String {
                            Text(tag).font(.system(size: 11, weight: .medium))
                                .foregroundColor(Color(MdPalette.accentText))
                                .padding(.horizontal, 6).frame(height: 18)
                                .background(RoundedRectangle(cornerRadius: 4).fill(Color(MdShellStyle.accentSoft)))
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture {
                // At once; a following double click connects (MdDoubleClickFollow).
                send(row.isSelf ? "info" : "open", row.id)
                if canConnect {
                    MdDoubleClickFollow.arm { send(nativeCoreRevision == nil ? "connect" : "followConnect", row.id) }
                }
            }

            if canConnect {
                iconButton("play.rectangle", size: 16, action: "connect")
                    .help(labels["connect"] ?? "")
            }
            iconButton("info.circle", size: 16, action: "info")
                .help(row.data["tooltip"] as? String ?? "")
            if row.isSelf {
                Spacer(minLength: 26).frame(width: 26)
            } else {
                iconButton("chevron.right", size: 11, action: "open")
            }
        }
        .padding(.leading, 16).padding(.trailing, 10)
        .frame(height: 56)
        .background(mdSwiftCardBackground(hovering))
        .onHover { hovering = $0 }
        .contextMenu {
            let menu = row.data["menu"] as? [String: String] ?? [:]
            if let connect = labels["connect"], !row.isSelf {
                Button(connect) { send("connect", row.id) }.disabled(!canConnect)
            }
            ForEach(["fileTransfer", "refresh", "rename", "info", "os-password", "fav", "copy", "delete"],
                    id: \.self) { action in
                if let title = menu[action] {
                    if action == "delete" { Divider() }
                    Button(title) { send("menu", [row.id, action]) }
                        .disabled(action == "fileTransfer" && !canConnect)
                }
            }
        }
    }

    private func iconButton(_ symbol: String, size: CGFloat, action: String) -> some View {
        Button(action: { send(action, row.id) }) {
            Image(systemName: symbol).font(.system(size: size))
                .foregroundColor(Color(MdShellStyle.textSecondary))
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }
}

@available(macOS 11, *)
private func mdSwiftCardBackground(_ hovering: Bool = false) -> some View {
    RoundedRectangle(cornerRadius: 8)
        .fill(Color(NSColor(md: hovering ? 0xF5F5F5 : 0xFBFBFB)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(NSColor(md: 0xEFEFEF))))
}

@available(macOS 11, *)
private func mdSwiftDeviceGlyph(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular) -> some View {
    Group {
        if let image = MdShellStyle.symbol(name, size, weight: weight, fallback: "desktopcomputer") {
            Image(nsImage: image).renderingMode(.template)
        }
    }
}
