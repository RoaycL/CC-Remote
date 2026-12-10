import SwiftUI

@available(macOS 11, *)
private final class MdSwiftPage: MdNativePage {
    private let pageKind: String
    override var kind: String { pageKind }
    let state = MdSwiftPageState()
    var visibleIDs: Set<String> = []
    var tracksPeers: Bool { kind == "allDevices" || kind == "favorites" }

    init<Content: View>(kind: String, content: (MdSwiftPage) -> Content) {
        pageKind = kind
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

    func allowsAllDevicesAction(_ action: String, value: Any?) -> Bool {
        let peer: String?
        if action == "connect" {
            peer = value as? String
        } else if action == "menu", let menu = value as? [String], menu.count == 2,
                  menu[1] == "fileTransfer" {
            peer = menu[0]
        } else {
            return true
        }
        guard let peer = peer else { return false }
        return statuses[peer] ?? peers[peer]?.online ?? true
    }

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
        let online = row.isSelf ? store.rendezvousOnline : (store.statuses[row.id] ?? peer?.online ?? canConnect)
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
