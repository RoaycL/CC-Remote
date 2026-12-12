import Foundation
import Darwin

@MainActor
final class MdNativeCore {
    static func prepareMain() {
        typealias Prepare = @convention(c) () -> Int32
        let process = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        if let symbol = dlsym(process, "md_native_core_prepare_main") {
            _ = unsafeBitCast(symbol, to: Prepare.self)()
        }
    }

    nonisolated static func bootstrapReport(_ request: String) -> String? {
        typealias Callback = @convention(c) (UInt64, UnsafePointer<UInt8>?, Int, UnsafeMutableRawPointer?) -> Void
        typealias Bootstrap = @convention(c) (UnsafePointer<UInt8>?, Int, Callback, UnsafeMutableRawPointer) -> Int32
        typealias Version = @convention(c) () -> UInt32
        let process = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let version = dlsym(process, "md_native_core_abi_version"),
              unsafeBitCast(version, to: Version.self)() == 1,
              let symbol = dlsym(process, "md_native_core_bootstrap_report") else { return nil }
        let bootstrap = unsafeBitCast(symbol, to: Bootstrap.self)
        var data: Data?
        let status = Array(request.utf8).withUnsafeBufferPointer { input in
            withUnsafeMutablePointer(to: &data) { output in
                bootstrap(input.baseAddress, input.count, { handle, bytes, count, context in
                    guard handle == 0, let bytes = bytes, let context = context,
                          count > 0, count <= 1024 * 1024 else { return }
                    context.assumingMemoryBound(to: Optional<Data>.self).pointee = Data(bytes: bytes, count: count)
                }, UnsafeMutableRawPointer(output))
            }
        }
        guard status == 0, let data = data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    enum Presentation: String, CaseIterable {
        case notice, incoming, lock, topBar

        var key: String { "nativeCore" + rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
        var event: String { key + "Action" }
        var operation: String {
            switch self {
            case .notice: return "service_notice"
            case .incoming: return "incoming"
            case .lock: return "lock_cover"
            case .topBar: return "top_bar"
            }
        }
        var fields: [String] {
            switch self {
            case .notice: return ["notice"]
            case .incoming: return ["banner", "full"]
            case .lock: return ["full"]
            case .topBar: return ["bar", "tools", "windowTitle"]
            }
        }
    }

    private struct PresentationState {
        let revision: Int
        var snapshot: [String: Any]?
    }

    private struct Context: Equatable, Sendable {
        let revision: Int
        let locale: String
        let selected: String
        let open: Bool

        init?(_ value: Any) {
            guard let args = value as? [String: Any],
                  let revision = args["revision"] as? Int, revision >= 0,
                  let locale = args["locale"] as? String,
                  let selected = args["selected"] as? String,
                  let open = args["open"] as? Bool else { return nil }
            self.revision = revision
            self.locale = locale
            self.selected = selected
            self.open = open
        }

        var payload: [String: any Sendable] { ["locale": locale, "selected": selected, "open": open] }

        func accepts(_ section: [String: Any]) -> Bool {
            guard section["id"] as? String == "assist", section["title"] is String,
                  section["symbol"] is String, section["open"] as? Bool == open,
                  let items = section["items"] as? [[String: Any]], items.count == 2,
                  items[0]["fallback"] is String else { return false }
            return zip(items, ["assist", "favorites"]).allSatisfy { item, id in
                item["id"] as? String == id && item["kind"] as? String == "tile" &&
                    item["label"] is String && item["symbol"] is String &&
                    item["selected"] as? Bool == (selected == id)
            }
        }
    }

    private let refresh: () -> Void
    private let dispatch: (String, String, Int) -> Void
    private var connection: MdNativeCoreConnection?
    private var context: Context?
    private var requestedRevision: Int?
    private var snapshot: [String: Any]?
    private var displayedRevision: Int?
    private var failed = false
    private var adopted: Set<String> = []
    private var devicesRevision: Int?
    private var devicesSnapshot: [String: Any]?
    private var displayedDevicesRevision: Int?
    private var devicesFailed = false
    private var allDevicesRevision: Int?
    private var allDevicesSnapshot: [String: Any]?
    private var displayedAllDevicesRevision: Int?
    private var allDevicesFailed = false
    var ownsAllDevices: Bool { displayedAllDevicesRevision != nil }
    private var favoritesRevision: Int?
    private var favoritesSnapshot: [String: Any]?
    private var displayedFavoritesRevision: Int?
    private var favoritesFailed = false
    var ownsFavorites: Bool { displayedFavoritesRevision != nil }
    private var assistPageRevision: Int?
    private var assistPageSnapshot: [String: Any]?
    private var displayedAssistPageRevision: Int?
    private var assistPageFailed = false
    var ownsAssistPage: Bool { displayedAssistPageRevision != nil }
    private var accountRevision: Int?
    private var accountSnapshot: [String: Any]?
    private var presentations: [Presentation: PresentationState] = [:]
    private var displayedPresentations: [Presentation: Int] = [:]
    private var failedPresentations: Set<Presentation> = []
    private(set) var raw: [String: Any]?

    static func hasPresentation(_ state: [String: Any]) -> Bool {
        Presentation.allCases.contains { state[$0.key] != nil }
    }

    init(refresh: @escaping () -> Void, dispatch: @escaping (String, String, Int) -> Void) {
        self.refresh = refresh
        self.dispatch = dispatch
    }

    deinit { connection?.stop() }

    func receive(_ state: [String: Any]) {
        raw = state
        guard state["on"] as? Bool == true else {
            retire()
            return
        }
        guard !failed else { return }
        defer { receivePresentations(state) }
        guard state["blocked"] as? Bool == false, state["full"] == nil,
              let value = state["nativeCore"] else {
            context = nil
            snapshot = nil
            clearDevices()
            clearAllDevices()
            clearFavorites()
            clearAssistPage()
            clearAccount()
            return
        }
        guard let next = Context(value) else {
            disable("invalid Dart context")
            return
        }
        defer {
            if let connection = connection {
                receiveDevices(state["nativeCoreDevices"], through: connection)
                receiveAllDevices(state["nativeCoreAllDevices"], through: connection)
                receiveFavorites(state["nativeCoreFavorites"], through: connection)
                receiveAssistPage(state["nativeCoreAssistPage"], through: connection)
                receiveAccount(state["nativeCoreAccount"], through: connection)
            }
        }
        if next == context { return }
        if let requestedRevision = requestedRevision, next.revision <= requestedRevision {
            disable("Dart context revision is stale")
            return
        }

        let connection = self.connection ?? MdNativeCoreConnection()
        self.connection = connection
        context = next
        requestedRevision = next.revision
        snapshot = nil
        connection.send("context", revision: next.revision, payload: next.payload,
                        expecting: "snapshot") { [weak self, weak connection] payload in
            guard let self = self, let connection = connection, self.connection === connection,
                  self.context == next else { return }
            if let payload = payload, next.accepts(payload) {
                self.snapshot = payload
            } else {
                self.disable("Rust snapshot missing or invalid")
            }
            self.refresh()
        }
    }

    private func receivePresentations(_ state: [String: Any]) {
        guard !failed else { return }
        for surface in Presentation.allCases {
            guard !failedPresentations.contains(surface), state["blocked"] as? Bool == false,
                  let args = state[surface.key] as? [String: Any],
                  let revision = args["revision"] as? Int, revision > 0,
                  let payload = args["payload"] as? [String: Any] else {
                presentations[surface] = nil
                continue
            }
            guard presentations[surface]?.revision != revision else { continue }
            let connection = self.connection ?? MdNativeCoreConnection()
            self.connection = connection
            presentations[surface] = PresentationState(revision: revision)
            connection.sendPresentation(surface.operation + "_context", revision: revision,
                                        payload: payload, expecting: "snapshot", large: surface == .incoming) {
                [weak self, weak connection] snapshot in
                guard let self = self, let connection = connection, self.connection === connection,
                      self.presentations[surface]?.revision == revision else { return }
                if let snapshot = snapshot, Set(snapshot.keys) == Set(surface.fields) {
                    self.presentations[surface]?.snapshot = snapshot
                } else if surface != .topBar {
                    self.disablePresentation(surface, "Rust snapshot missing or invalid")
                }
                self.refresh()
            }
        }
    }

    private func mergePresentations(into state: inout [String: Any]) -> [Presentation: Int] {
        var displayed: [Presentation: Int] = [:]
        for (surface, entry) in presentations {
            guard let snapshot = entry.snapshot else { continue }
            if surface == .topBar {
                if mergeTopBar(snapshot, revision: entry.revision, into: &state) {
                    displayed[surface] = entry.revision
                }
                continue
            }
            var fields: [String: Any] = [:]
            for field in surface.fields {
                var dart = state[field] as? [String: Any]
                dart?.removeValue(forKey: "nativeCoreInputRevision")
                if var projected = snapshot[field] as? [String: Any], var dart = dart {
                    let pinLabel = surface == .lock ? dart.removeValue(forKey: "pinLabel") : nil
                    if surface == .incoming && field == "full", let timers = Self.incomingDisplayTimers(dart) {
                        Self.bindIncomingTimers(timers, into: &projected)
                    }
                    guard NSDictionary(dictionary: dart).isEqual(to: projected) else { continue }
                    if let pinLabel = pinLabel { projected["pinLabel"] = pinLabel }
                    projected["nativeCoreInputRevision"] = entry.revision
                    projected["nativeCoreRevision"] = entry.revision
                    fields[field] = projected
                } else if snapshot[field] is NSNull, dart == nil {
                    fields[field] = NSNull()
                }
            }
            guard fields.count == surface.fields.count else {
                disablePresentation(surface, "Rust snapshot differs from Dart")
                continue
            }
            for (field, value) in fields { state[field] = value is NSNull ? nil : value }
            displayed[surface] = entry.revision
        }
        return displayed
    }

    private func mergeTopBar(_ snapshot: [String: Any], revision: Int,
                             into state: inout [String: Any]) -> Bool {
        guard var bar = snapshot["bar"] as? [String: Any],
              let dartBar = state["bar"] as? [String: Any],
              let tools = snapshot["tools"] as? [[String: Any]],
              let dartTools = state["tools"] as? [[String: Any]],
              let title = snapshot["windowTitle"] as? String,
              title == state["windowTitle"] as? String,
              NSDictionary(dictionary: bar).isEqual(to: dartBar),
              NSArray(array: tools).isEqual(to: dartTools) else { return false }
        bar["nativeCoreRevision"] = revision
        state["bar"] = bar
        state["tools"] = tools
        state["windowTitle"] = title
        return true
    }

    private func disablePresentation(_ surface: Presentation, _ reason: String) {
        logFallback(surface.rawValue, reason)
        failedPresentations.insert(surface)
        presentations[surface] = nil
    }

    func activatePresentation(_ surface: Presentation, id: String, value: Int?, revision: Int,
                              rust: Bool, deliver: @escaping @MainActor @Sendable ([String: Any]) -> Void) {
        guard acceptsPresentation(surface, revision: revision, rust: rust) else { return }
        var action: [String: any Sendable] = ["id": id]
        if let value = value { action["value"] = value }
        var event: [String: Any] = ["revision": revision]
        if let value = value { event["value"] = value }
        if !rust {
            deliver(event)
            return
        }
        let sentAction = action
        connection?.send(surface.operation + "_activate", revision: revision, payload: sentAction,
                         expecting: "presentation_action") { [weak self] reply in
            guard let self = self, self.acceptsPresentation(surface, revision: revision, rust: true) else { return }
            if reply?.count == 1, reply?["rejected"] as? Bool == true { return }
            var action = reply
            let copy = surface == .topBar ? action?.removeValue(forKey: "copyPeerId") : nil
            guard var event = action, NSDictionary(dictionary: event).isEqual(to: sentAction) else {
                self.disablePresentation(surface, "Rust action reply missing or invalid")
                self.refresh()
                return
            }
            if let copy = copy { event["copyPeerId"] = copy }
            event.removeValue(forKey: "id")
            event["revision"] = revision
            deliver(event)
        }
    }

    private func acceptsPresentation(_ surface: Presentation, revision: Int, rust: Bool) -> Bool {
        guard let args = raw?[surface.key] as? [String: Any],
              args["revision"] as? Int == revision, raw?["blocked"] as? Bool == false else { return false }
        if !rust { return displayedPresentations[surface] == nil }
        return presentations[surface]?.revision == revision && displayedPresentations[surface] == revision
    }

    func incomingTimers(_ args: [String: Any],
                        deliver: @escaping @MainActor @Sendable (Int, [String: Any]) -> Void) {
        guard let sample = args[Presentation.incoming.key] as? [String: Any],
              let revision = sample["revision"] as? Int, let clock = sample["payload"] as? [String: Any],
              var full = raw?["full"] as? [String: Any],
              full["nativeCoreInputRevision"] as? Int == revision,
              let title = args["title"] as? String, let durations = args["durations"] as? [String: String]
        else { return }
        let dart: [String: any Sendable] = ["title": title, "durations": durations]
        Self.bindIncomingTimers(dart, into: &full)
        raw?["full"] = full
        guard acceptsPresentation(.incoming, revision: revision, rust: true),
              let connection = connection else {
            deliver(revision, dart)
            return
        }
        connection.sendPresentation("incoming_timers", revision: revision, payload: clock,
                                    expecting: "timers", large: true) { [weak self] timers in
            guard let self = self, self.acceptsPresentation(.incoming, revision: revision, rust: true),
                  let full = self.raw?["full"] as? [String: Any], let latest = Self.incomingDisplayTimers(full),
                  NSDictionary(dictionary: latest).isEqual(to: dart) else { return }
            if let timers = timers, NSDictionary(dictionary: timers).isEqual(to: dart) {
                deliver(revision, timers)
            } else {
                self.disablePresentation(.incoming, "Rust timers differ from Dart")
                self.refresh()
                deliver(revision, dart)
            }
        }
    }

    private static func incomingDisplayTimers(_ full: [String: Any]) -> [String: Any]? {
        guard let title = full["title"] as? String, let rows = full["sessions"] as? [[String: Any]] else { return nil }
        let durations = rows.reduce(into: [String: String]()) { durations, row in
            if let id = row["id"] as? Int, let duration = row["duration"] as? String {
                durations[String(id)] = duration
            }
        }
        return ["title": title, "durations": durations]
    }

    private static func bindIncomingTimers(_ timers: [String: Any], into full: inout [String: Any]) {
        guard let title = timers["title"] as? String, let durations = timers["durations"] as? [String: String],
              let rows = full["sessions"] as? [[String: Any]] else { return }
        full["title"] = title
        full["sessions"] = rows.map { row -> [String: Any] in
            var row = row
            if let id = row["id"] as? Int, let duration = durations[String(id)] {
                row["duration"] = duration
            }
            return row
        }
    }

    private func receiveDevices(_ value: Any?, through connection: MdNativeCoreConnection) {
        guard !devicesFailed, let value = value else {
            if devicesRevision != nil, displayedDevicesRevision != nil {
                logFallback("devices", "native core context unavailable")
            }
            clearDevices()
            return
        }
        guard let args = value as? [String: Any],
              let revision = args["revision"] as? Int, revision >= 0,
              let payload = args["payload"] as? [String: Any] else {
            disableDevices("invalid Dart context")
            return
        }
        guard revision != devicesRevision else { return }
        devicesRevision = revision
        devicesSnapshot = nil
        connection.sendDevicesContext(payload, revision: revision) { [weak self, weak connection] payload in
            guard let self = self, let connection = connection, self.connection === connection,
                  self.devicesRevision == revision else { return }
            if let payload = payload, payload["id"] as? String == "devices" {
                self.devicesSnapshot = payload
            } else {
                self.disableDevices("Rust snapshot missing or invalid")
            }
            self.refresh()
        }
    }

    func applyLatest(_ apply: ([String: Any]) -> Bool) -> Bool {
        guard let raw = raw else { return false }
        var state = raw
        var revision: Int?
        if let snapshot = snapshot, let context = context {
            if let merged = replacingAssist(in: raw, with: snapshot) {
                state = merged
                revision = context.revision
            } else {
                disable("Dart sidebar section missing or ambiguous")
            }
        }
        let devicesRevision = mergeDevices(into: &state)
        var pageRevision = mergeAllDevices(into: &state)
        var favoritesRevision = mergeFavorites(into: &state)
        var assistPageRevision = mergeAssistPage(into: &state)
        var accountRevision = mergeAccount(into: &state)
        var presentationRevisions = mergePresentations(into: &state)
        var applied = apply(state)
        if !applied, !presentationRevisions.isEmpty {
            for surface in presentationRevisions.keys {
                disablePresentation(surface, "native renderer rejected the snapshot")
                for field in surface.fields { state[field] = raw[field] }
            }
            presentationRevisions.removeAll()
            applied = apply(state)
        }
        if !applied {
            if pageRevision != nil || favoritesRevision != nil ||
                assistPageRevision != nil || accountRevision != nil {
                if pageRevision != nil { disableAllDevices("native renderer rejected the snapshot") }
                if favoritesRevision != nil { disableFavorites("native renderer rejected the snapshot") }
                if assistPageRevision != nil { disableAssistPage("native renderer rejected the snapshot") }
                pageRevision = nil
                favoritesRevision = nil
                assistPageRevision = nil
                state["page"] = raw["page"]
                if accountRevision != nil {
                    logFallback("account", "native renderer rejected the snapshot")
                    accountSnapshot = nil
                    accountRevision = nil
                    state["tools"] = raw["tools"]
                }
                guard apply(state) else {
                    close(fallingBack: "native shell could not render")
                    return false
                }
            } else {
                close(fallingBack: "native shell could not render")
                return false
            }
        }
        displayedPresentations = presentationRevisions
        for (surface, revision) in presentationRevisions { logAdoption(surface.rawValue, revision) }
        // A cover or shell-off report can leave the old views in place.
        if raw["on"] as? Bool == true, !(raw["full"] is [String: Any]) {
            displayedRevision = revision
            displayedDevicesRevision = devicesRevision
            displayedAllDevicesRevision = pageRevision
            displayedFavoritesRevision = favoritesRevision
            displayedAssistPageRevision = assistPageRevision
            logAdoption("assist", revision)
            logAdoption("devices", devicesRevision)
            logAdoption("allDevices", pageRevision)
            logAdoption("favorites", favoritesRevision)
            logAdoption("assist page", assistPageRevision)
            logAdoption("account", accountRevision)
        }
        return true
    }

    private func replacingAssist(in state: [String: Any], with snapshot: [String: Any]) -> [String: Any]? {
        guard var sections = state["sections"] as? [[String: Any]] else { return nil }
        let matches = sections.indices.filter { sections[$0]["id"] as? String == "assist" }
        guard matches.count == 1, let index = matches.first else { return nil }
        sections[index] = snapshot
        var merged = state
        merged["sections"] = sections
        return merged
    }

    private func mergeDevices(into state: inout [String: Any]) -> Int? {
        guard let revision = devicesRevision, let snapshot = devicesSnapshot else { return nil }
        guard var sections = state["sections"] as? [[String: Any]] else {
            disableDevices("Dart sidebar sections missing")
            return nil
        }
        let matches = sections.indices.filter { sections[$0]["id"] as? String == "devices" }
        guard matches.count == 1, let index = matches.first,
              NSDictionary(dictionary: snapshot).isEqual(to: sections[index]) else {
            disableDevices("Rust snapshot differs from Dart")
            return nil
        }
        sections[index] = snapshot
        state["sections"] = sections
        return revision
    }

    func activate(_ id: String, allowed: Bool) -> Bool {
        guard let revision = displayedRevision else { return false }
        guard allowed, let context = context, context.revision == revision, context.open,
              let connection = connection else { return true }
        connection.send("activate", revision: revision, payload: ["id": id],
                        expecting: "navigate") { [weak self, weak connection] payload in
            guard let self = self, let connection = connection, self.connection === connection,
                  self.context == context, self.displayedRevision == revision else { return }
            guard payload?["id"] as? String == id else {
                self.disable("Rust action reply missing or invalid")
                self.refresh()
                return
            }
            self.dispatch("nativeCoreNavigate", id, revision)
        }
        return true
    }

    func activateDevices(_ id: String, allowed: Bool) -> Bool {
        guard let revision = displayedDevicesRevision else { return false }
        guard allowed, devicesRevision == revision, let snapshot = devicesSnapshot,
              let connection = connection else { return true }
        let toggle = id == "devices"
        // SwiftUI may still deliver an action from a row removed by a root view update.
        if !toggle {
            guard snapshot["open"] as? Bool == true,
                  let items = snapshot["items"] as? [[String: Any]],
                  items.contains(where: { $0["id"] as? String == id }) else { return true }
        }
        connection.send("devices_activate", revision: revision, payload: ["id": id],
                        expecting: toggle ? "toggle" : "navigate") { [weak self, weak connection] payload in
            guard let self = self, let connection = connection, self.connection === connection,
                  self.devicesRevision == revision, self.displayedDevicesRevision == revision else { return }
            guard payload?["id"] as? String == id else {
                self.disableDevices("Rust action reply missing or invalid")
                self.refresh()
                return
            }
            self.dispatch(toggle ? "nativeCoreDevicesToggle" : "nativeCoreDevicesNavigate", id, revision)
        }
        return true
    }

    func close(fallingBack reason: String? = nil) {
        if let reason = reason, raw?["nativeCore"] != nil || requestedRevision != nil {
            disable(reason)
        } else {
            failed = true
            retire()
        }
        raw = nil
    }

    private func logAdoption(_ surface: String, _ revision: Int?) {
        if revision != nil, adopted.insert(surface).inserted {
            NSLog("MyDesk native core adopted %@", surface)
        }
    }

    private func logFallback(_ surface: String, _ reason: String) {
        NSLog("MyDesk native core falling back to Dart for %@: %@", surface, reason)
    }

    private func disable(_ reason: String) {
        guard !failed else { return }
        failed = true
        logFallback("assist", reason)
        if !devicesFailed, raw?["nativeCoreDevices"] != nil {
            logFallback("devices", reason)
        }
        if !allDevicesFailed, (raw?["page"] as? [String: Any])?["kind"] as? String == "allDevices",
           raw?["nativeCoreAllDevices"] != nil {
            logFallback("allDevices", reason)
        }
        if !favoritesFailed, (raw?["page"] as? [String: Any])?["kind"] as? String == "favorites",
           raw?["nativeCoreFavorites"] != nil {
            logFallback("favorites", reason)
        }
        if !assistPageFailed, raw?["nativeCoreAssistPage"] != nil {
            logFallback("assist page", reason)
        }
        retire()
    }

    private func disableDevices(_ reason: String) {
        logFallback("devices", reason)
        devicesFailed = true
        clearDevices()
    }

    private func clearDevices() {
        devicesRevision = nil
        devicesSnapshot = nil
    }

    private func retire() {
        connection?.stop()
        connection = nil
        context = nil
        requestedRevision = nil
        snapshot = nil
        clearDevices()
        clearAllDevices()
        clearFavorites()
        clearAssistPage()
        clearAccount()
        presentations.removeAll()
        displayedPresentations.removeAll()
    }
}

private extension MdNativeCore {
    func receiveAssistPage(_ value: Any?, through connection: MdNativeCoreConnection) {
        guard !assistPageFailed, let value = value else {
            clearAssistPage()
            return
        }
        guard let args = value as? [String: Any], let revision = args["revision"] as? Int,
              revision > 0, assistPageRevision.map({ revision >= $0 }) ?? true,
              let payload = args["payload"] as? [String: Any],
              (raw?["page"] as? [String: Any])?["kind"] as? String == "assist" else {
            disableAssistPage("invalid Dart context")
            return
        }
        guard revision != assistPageRevision else { return }
        assistPageRevision = revision
        assistPageSnapshot = nil
        connection.sendAssistPageContext(payload, revision: revision) { [weak self, weak connection] snapshot in
            guard let self = self, let connection = connection, self.connection === connection,
                  self.assistPageRevision == revision else { return }
            if let snapshot = snapshot, snapshot["kind"] as? String == "assist",
               let device = snapshot["device"] as? [String: Any], device["code"] == nil {
                self.assistPageSnapshot = snapshot
            } else {
                self.disableAssistPage("Rust snapshot missing or invalid")
            }
            self.refresh()
        }
    }

    func mergeAssistPage(into state: inout [String: Any]) -> Int? {
        guard let revision = assistPageRevision, var snapshot = assistPageSnapshot,
              let page = state["page"] as? [String: Any], page["kind"] as? String == "assist" else { return nil }
        guard var device = snapshot["device"] as? [String: Any],
              let code = (page["device"] as? [String: Any])?["code"] as? String,
              page["nativeCoreAssistRevision"] as? Int == revision else {
            disableAssistPage("Dart device display missing")
            return nil
        }
        device["code"] = device["temp"] as? Bool == true ? code : ""
        snapshot["device"] = device
        snapshot["nativeCoreAssistRevision"] = revision
        var dartPage = page
        let remoteSetup = dartPage.removeValue(forKey: "remoteSetup")
        guard NSDictionary(dictionary: snapshot).isEqual(to: dartPage) else {
            disableAssistPage("Rust snapshot differs from Dart")
            return nil
        }
        snapshot["remoteSetup"] = remoteSetup
        snapshot["nativeCoreRevision"] = revision
        state["page"] = snapshot
        return revision
    }

    func canActivateAssistPage(_ revision: Int) -> Bool {
        assistPageRevision == revision && displayedAssistPageRevision == revision && assistPageSnapshot != nil
    }

    func clearAssistPage() {
        assistPageRevision = nil
        assistPageSnapshot = nil
    }

    func disableAssistPage(_ reason: String) {
        logFallback("assist page", reason)
        assistPageFailed = true
        clearAssistPage()
    }
}

extension MdNativeCore {
    func acceptsDartAssistPage(_ revision: Int) -> Bool {
        guard displayedAssistPageRevision == nil, let raw = raw, raw["on"] as? Bool == true,
              raw["blocked"] as? Bool == false, raw["full"] == nil,
              let page = raw["page"] as? [String: Any] else { return false }
        return page["kind"] as? String == "assist" && page["nativeCoreAssistRevision"] as? Int == revision
    }

    func activateAssistPage(_ id: String, value: Any?, revision: Int,
                            dispatch: @escaping @MainActor @Sendable ([String: Any]) -> Void) {
        guard canActivateAssistPage(revision), let connection = connection else { return }
        var request: [String: any Sendable] = ["id": id]
        switch id {
        case "setup", "method", "codeMenu":
            guard let index = value as? Int else { return }
            request["value"] = index
        case "service":
            guard let on = value as? Bool else { return }
            request["value"] = on
        case "connect":
            guard let peer = value as? String else { return }
            request["value"] = peer
        case "share", "change", "copyId", "toggleCode":
            guard value == nil else { return }
        default: return
        }
        let action = request
        connection.send("assist_page_activate", revision: revision, payload: action,
                        expecting: "page_action") { [weak self, weak connection] payload in
            guard let self = self, let connection = connection, self.connection === connection,
                  self.canActivateAssistPage(revision) else { return }
            if payload?.count == 1, payload?["rejected"] as? Bool == true { return }
            guard let payload = payload, NSDictionary(dictionary: action).isEqual(to: payload) else {
                self.disableAssistPage("Rust action reply missing or invalid")
                self.refresh()
                return
            }
            var event = payload
            event["revision"] = revision
            dispatch(event)
        }
    }
}

private extension MdNativeCore {
    func receiveAccount(_ value: Any?, through connection: MdNativeCoreConnection) {
        guard let args = value as? [String: Any],
              let revision = args["revision"] as? Int, revision > 0,
              let payload = args["payload"] as? [String: String] else {
            clearAccount()
            return
        }
        guard revision > (accountRevision ?? 0) else { return }
        accountRevision = revision
        accountSnapshot = nil
        connection.send("account_context", revision: revision, payload: payload,
                        expecting: "snapshot") { [weak self, weak connection] payload in
            guard let self = self, let connection = connection, self.connection === connection,
                  self.accountRevision == revision else { return }
            guard let payload = payload, payload["id"] as? String == "account" else { return }
            self.accountSnapshot = payload
            self.refresh()
        }
    }

    func clearAccount() {
        accountRevision = nil
        accountSnapshot = nil
    }

    func mergeAccount(into state: inout [String: Any]) -> Int? {
        guard let revision = accountRevision, let snapshot = accountSnapshot else { return nil }
        guard replaceAccount(in: &state, with: snapshot) else {
            accountSnapshot = nil
            return nil
        }
        return revision
    }

    func replaceAccount(in state: inout [String: Any], with snapshot: [String: Any]) -> Bool {
        guard var tools = state["tools"] as? [[String: Any]],
              let tool = snapshot["tool"], let header = snapshot["header"],
              let avatar = snapshot["avatar"], avatar is NSNull || avatar is String else { return false }
        let indices = tools.indices.filter {
            let id = tools[$0]["id"] as? String
            return id == "login" || id == "account"
        }
        let avatarKey = avatar as? String
        if let tool = tool as? [String: Any] {
            guard indices.count == 1, let index = indices.first,
                  NSDictionary(dictionary: tool).isEqual(to: tools[index]) else { return false }
            tools[index] = tool
        } else if !(tool is NSNull) || !indices.isEmpty {
            return false
        }
        if var page = state["page"] as? [String: Any], page["kind"] as? String == "account" {
            guard let header = header as? [String: String],
                  let name = header["name"], name == page["name"] as? String,
                  let handle = header["handle"], handle == page["handle"] as? String,
                  let initial = header["initial"], initial == page["initial"] as? String,
                  avatarKey == page["avatar"] as? String else { return false }
            page["name"] = name
            page["handle"] = handle
            page["initial"] = initial
            page["avatar"] = avatarKey
            state["page"] = page
        } else if !(header is NSNull) {
            return false
        }
        state["tools"] = tools
        return true
    }
}

private extension MdNativeCore {
    func receiveAllDevices(_ value: Any?, through connection: MdNativeCoreConnection) {
        guard !allDevicesFailed, let value = value else {
            if allDevicesRevision != nil, displayedAllDevicesRevision != nil,
               (raw?["page"] as? [String: Any])?["kind"] as? String == "allDevices" {
                logFallback("allDevices", "native core context unavailable")
            }
            clearAllDevices()
            return
        }
        guard let args = value as? [String: Any], let revision = args["revision"] as? Int,
              revision > 0, let page = raw?["page"] as? [String: Any] else {
            disableAllDevices("invalid Dart context")
            return
        }
        if page["kind"] as? String == "device", args["payload"] == nil {
            // The double-click monitor may still follow the click that opened this detail.
            if allDevicesRevision != revision { clearAllDevices() }
            return
        }
        guard page["kind"] as? String == "allDevices", let payload = args["payload"] as? [String: Any] else {
            disableAllDevices("invalid Dart context")
            return
        }
        guard revision != allDevicesRevision else { return }
        allDevicesRevision = revision
        allDevicesSnapshot = nil
        connection.sendAllDevicesContext(payload, revision: revision) { [weak self, weak connection] payload in
            guard let self = self, let connection = connection, self.connection === connection,
                  self.allDevicesRevision == revision,
                  (self.raw?["page"] as? [String: Any])?["kind"] as? String == "allDevices" else { return }
            if let payload = payload, payload["kind"] as? String == "allDevices" {
                self.allDevicesSnapshot = payload
            } else {
                self.disableAllDevices("Rust snapshot missing or invalid")
            }
            self.refresh()
        }
    }

    func mergeAllDevices(into state: inout [String: Any]) -> Int? {
        guard let revision = allDevicesRevision, var snapshot = allDevicesSnapshot,
              let page = state["page"] as? [String: Any], page["kind"] as? String == "allDevices" else {
            return nil
        }
        guard NSDictionary(dictionary: snapshot).isEqual(to: page) else {
            disableAllDevices("Rust snapshot differs from Dart")
            return nil
        }
        snapshot["nativeCoreRevision"] = revision
        state["page"] = snapshot
        return revision
    }

    func canActivateAllDevices(_ revision: Int, followPeer: String?) -> Bool {
        guard allDevicesRevision == revision, allDevicesSnapshot != nil,
              let page = raw?["page"] as? [String: Any] else { return false }
        if page["kind"] as? String == "allDevices" { return displayedAllDevicesRevision == revision }
        guard let followPeer = followPeer else { return false }
        return page["kind"] as? String == "device" && page["id"] as? String == followPeer
    }

    func disableAllDevices(_ reason: String) {
        logFallback("allDevices", reason)
        allDevicesFailed = true
        clearAllDevices()
    }

    func clearAllDevices() {
        allDevicesRevision = nil
        allDevicesSnapshot = nil
    }
}

extension MdNativeCore {
    func activateAllDevices(_ id: String, value: Any?, revision: Int,
                            dispatch: @escaping @MainActor @Sendable (String, [String: Any]) -> Void) {
        let follow = id == "followConnect"
        let followPeer = follow ? value as? String : nil
        guard canActivateAllDevices(revision, followPeer: followPeer), let connection = connection else { return }
        let actionID = follow ? "connect" : id
        var request: [String: any Sendable] = ["id": actionID]
        switch actionID {
        case "tip":
            guard value == nil else { return }
        case "group", "open", "info", "connect":
            guard let target = value as? String else { return }
            request["value"] = target
        case "menu":
            guard let target = value as? [String], target.count == 2 else { return }
            request["value"] = target
        default: return
        }
        let action = request
        connection.send("all_devices_activate", revision: revision, payload: action,
                        expecting: "page_action") { [weak self, weak connection] payload in
            guard let self = self, let connection = connection, self.connection === connection,
                  self.canActivateAllDevices(revision, followPeer: followPeer) else { return }
            var reply = payload
            let readback = (actionID == "tip" || actionID == "group")
                && reply?["preferenceReadback"] as? Bool == true
            if readback { reply?.removeValue(forKey: "preferenceReadback") }
            guard var event = reply, NSDictionary(dictionary: action).isEqual(to: event) else {
                self.disableAllDevices("Rust action reply missing or invalid")
                self.refresh()
                return
            }
            if readback { event["preferenceReadback"] = true }
            event["revision"] = revision
            if follow { event["follow"] = true }
            dispatch(actionID, event)
        }
    }
}

private extension MdNativeCore {
    func receiveFavorites(_ value: Any?, through connection: MdNativeCoreConnection) {
        guard !favoritesFailed, let value = value else {
            if favoritesRevision != nil, displayedFavoritesRevision != nil,
               (raw?["page"] as? [String: Any])?["kind"] as? String == "favorites" {
                logFallback("favorites", "native core context unavailable")
            }
            clearFavorites()
            return
        }
        guard let args = value as? [String: Any], let revision = args["revision"] as? Int,
              revision > 0, let page = raw?["page"] as? [String: Any] else {
            disableFavorites("invalid Dart context")
            return
        }
        if page["kind"] as? String == "device", args["payload"] == nil {
            // Keep the revision for the second click of the gesture that opened this detail.
            if favoritesRevision != revision { clearFavorites() }
            return
        }
        guard page["kind"] as? String == "favorites", let payload = args["payload"] as? [String: Any] else {
            disableFavorites("invalid Dart context")
            return
        }
        guard revision != favoritesRevision else { return }
        favoritesRevision = revision
        favoritesSnapshot = nil
        connection.sendFavoritesContext(payload, revision: revision) { [weak self, weak connection] payload in
            guard let self = self, let connection = connection, self.connection === connection,
                  self.favoritesRevision == revision,
                  (self.raw?["page"] as? [String: Any])?["kind"] as? String == "favorites" else { return }
            if let payload = payload, payload["kind"] as? String == "favorites" {
                self.favoritesSnapshot = payload
            } else {
                self.disableFavorites("Rust snapshot missing or invalid")
            }
            self.refresh()
        }
    }

    func mergeFavorites(into state: inout [String: Any]) -> Int? {
        guard let revision = favoritesRevision, var snapshot = favoritesSnapshot,
              let page = state["page"] as? [String: Any], page["kind"] as? String == "favorites" else {
            return nil
        }
        guard NSDictionary(dictionary: snapshot).isEqual(to: page) else {
            disableFavorites("Rust snapshot differs from Dart")
            return nil
        }
        snapshot["nativeCoreRevision"] = revision
        state["page"] = snapshot
        return revision
    }

    func canActivateFavorites(_ revision: Int, followPeer: String?) -> Bool {
        guard favoritesRevision == revision, favoritesSnapshot != nil,
              let page = raw?["page"] as? [String: Any] else { return false }
        if page["kind"] as? String == "favorites" { return displayedFavoritesRevision == revision }
        guard let followPeer = followPeer else { return false }
        return page["kind"] as? String == "device" && page["id"] as? String == followPeer
    }

    func disableFavorites(_ reason: String) {
        logFallback("favorites", reason)
        favoritesFailed = true
        clearFavorites()
    }

    func clearFavorites() {
        favoritesRevision = nil
        favoritesSnapshot = nil
    }
}

extension MdNativeCore {
    var acceptsDartFavorites: Bool {
        guard !ownsFavorites, let raw = raw, raw["on"] as? Bool == true,
              raw["blocked"] as? Bool == false, raw["full"] == nil else { return false }
        return (raw["page"] as? [String: Any])?["kind"] as? String == "favorites"
    }

    func activateFavorites(_ id: String, value: Any?, revision: Int,
                           dispatch: @escaping @MainActor @Sendable (String, [String: Any]) -> Void) {
        let follow = id == "followConnect"
        let followPeer = follow ? value as? String : nil
        guard canActivateFavorites(revision, followPeer: followPeer), let connection = connection else { return }
        let actionID = follow ? "connect" : id
        var request: [String: any Sendable] = ["id": actionID]
        switch actionID {
        case "add":
            guard value == nil else { return }
        case "open", "connect":
            guard let target = value as? String else { return }
            request["value"] = target
        case "menu":
            guard let choice = value as? [String: Any], let peer = choice["peer"] as? String,
                  let item = choice["choice"] as? Int else { return }
            let menu: [String: any Sendable] = ["peer": peer, "choice": item]
            request["value"] = menu
        default: return
        }
        let action = request
        connection.send("favorites_activate", revision: revision, payload: action,
                        expecting: "page_action") { [weak self, weak connection] payload in
            guard let self = self, let connection = connection, self.connection === connection,
                  self.canActivateFavorites(revision, followPeer: followPeer) else { return }
            guard let payload = payload, NSDictionary(dictionary: action).isEqual(to: payload) else {
                self.disableFavorites("Rust action reply missing or invalid")
                self.refresh()
                return
            }
            var event = payload
            event["revision"] = revision
            if follow { event["follow"] = true }
            dispatch(actionID, event)
        }
    }
}

// Mutable connection fields are confined to the serial queue, including the
// synchronous callback from Rust. A connection represents at most one handle.
private final class MdNativeCoreConnection: @unchecked Sendable {
    private typealias Version = @convention(c) () -> UInt32
    private typealias Callback = @convention(c) (UInt64, UnsafePointer<UInt8>?, Int, UnsafeMutableRawPointer?) -> Void
    private typealias Start = @convention(c) (Callback?, UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt64>?) -> Int32
    private typealias Event = @convention(c) (UInt64, UnsafePointer<UInt8>?, Int) -> Int32
    private typealias Stop = @convention(c) (UInt64) -> Int32

    private struct Symbols: Sendable {
        let abi: UInt32
        let start: Start
        let event: Event
        let stop: Stop
    }

    private static let queue = DispatchQueue(label: "mydesk.native-core", qos: .userInitiated)
    private static let maxJSONLength = 16 * 1024
    private static let maxPageInputLength = 256 * 1024
    private static let maxPageReplyLength = 1024 * 1024
    private static let symbols: Symbols? = {
        let process = UnsafeMutableRawPointer(bitPattern: -2) // Darwin RTLD_DEFAULT
        guard let version = dlsym(process, "md_native_core_abi_version"),
              let start = dlsym(process, "md_native_core_start"),
              let event = dlsym(process, "md_native_core_event"),
              let stop = dlsym(process, "md_native_core_stop") else {
            NSLog("MyDesk native core unavailable: missing ABI symbols")
            return nil
        }
        let abi = unsafeBitCast(version, to: Version.self)()
        guard abi == 1 else {
            NSLog("MyDesk native core unavailable: unsupported ABI %u", abi)
            return nil
        }
        return Symbols(abi: abi, start: unsafeBitCast(start, to: Start.self),
                       event: unsafeBitCast(event, to: Event.self),
                       stop: unsafeBitCast(stop, to: Stop.self))
    }()

    private enum Reply {
        case empty, invalid, data(Data)
    }

    // The standard codec creates a fresh object graph, and the shell only reads it.
    private struct Payload: @unchecked Sendable {
        let values: [String: Any]
    }

    private var handle: UInt64 = 0
    private var reply: Reply = .empty
    private var replyLimit = maxJSONLength
    private static let callback: Callback = { handle, json, len, ctx in
        guard let ctx = ctx else { return }
        let connection = Unmanaged<MdNativeCoreConnection>.fromOpaque(ctx).takeUnretainedValue()
        guard case .empty = connection.reply, handle != 0, handle == connection.handle,
              let json = json, len > 0, len <= connection.replyLimit else {
            connection.reply = .invalid
            return
        }
        connection.reply = .data(Data(bytes: json, count: len))
    }

    init() {
        Self.queue.async {
            guard let symbols = Self.symbols else { return }
            let context = Unmanaged.passRetained(self)
            var handle: UInt64 = 0
            let status = symbols.start(Self.callback, context.toOpaque(), &handle)
            if status == 0, handle != 0 {
                self.handle = handle
                NSLog("MyDesk native core started (ABI %u)", symbols.abi)
            } else {
                NSLog("MyDesk native core start failed (status %d)", status)
                context.release()
            }
        }
    }

    func send(_ op: String, revision: Int, payload: [String: any Sendable], expecting: String,
              receive: @escaping @MainActor @Sendable ([String: Any]?) -> Void) {
        send(revision: revision, expecting: expecting, makeInput: {
            try? JSONSerialization.data(withJSONObject: ["op": op, "revision": revision, "payload": payload])
        }, receive: receive)
    }

    func sendDevicesContext(_ payload: [String: Any], revision: Int,
                            receive: @escaping @MainActor @Sendable ([String: Any]?) -> Void) {
        let signedIn = payload["signedIn"] as? Bool == true
        let inputLimit = signedIn ? Self.maxPageInputLength : Self.maxJSONLength
        let replyLimit = signedIn ? Self.maxPageReplyLength : Self.maxJSONLength
        let payload = Payload(values: payload)
        send(revision: revision, expecting: "snapshot", replyLimit: replyLimit, makeInput: {
            let request: [String: Any] = ["op": "devices_context", "revision": revision,
                                          "payload": payload.values]
            guard JSONSerialization.isValidJSONObject(request),
                  let input = try? JSONSerialization.data(withJSONObject: request),
                  input.count <= inputLimit else { return nil }
            return input
        }, receive: receive)
    }

    func sendPresentation(_ op: String, revision: Int, payload: [String: Any], expecting: String, large: Bool,
                          receive: @escaping @MainActor @Sendable ([String: Any]?) -> Void) {
        let payload = Payload(values: payload)
        send(revision: revision, expecting: expecting, replyLimit: large ? Self.maxPageReplyLength : Self.maxJSONLength,
             makeInput: {
            let request: [String: Any] = ["op": op, "revision": revision, "payload": payload.values]
            guard let input = try? JSONSerialization.data(withJSONObject: request),
                  input.count <= (large ? Self.maxPageInputLength : Self.maxJSONLength) else { return nil }
            return input
        }, receive: receive)
    }

    func sendAssistPageContext(_ payload: [String: Any], revision: Int,
                               receive: @escaping @MainActor @Sendable ([String: Any]?) -> Void) {
        let payload = Payload(values: payload)
        send(revision: revision, expecting: "snapshot", makeInput: {
            let request: [String: Any] = ["op": "assist_page_context", "revision": revision,
                                          "payload": payload.values]
            guard JSONSerialization.isValidJSONObject(request),
                  let input = try? JSONSerialization.data(withJSONObject: request),
                  input.count <= Self.maxJSONLength else { return nil }
            return input
        }, receive: receive)
    }

    func sendAllDevicesContext(_ payload: [String: Any], revision: Int,
                               receive: @escaping @MainActor @Sendable ([String: Any]?) -> Void) {
        let payload = Payload(values: payload)
        Self.queue.async {
            let reply = self.request({
                let request: [String: Any] = ["op": "all_devices_context", "revision": revision,
                                              "payload": payload.values]
                guard JSONSerialization.isValidJSONObject(request),
                      let input = try? JSONSerialization.data(withJSONObject: request),
                      input.count <= Self.maxPageInputLength else { return nil }
                return input
            }, replyLimit: Self.maxPageReplyLength)
            let result: Payload?
            if let reply = reply,
               let message = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any],
               message["op"] as? String == "snapshot", message["revision"] as? Int == revision,
               let payload = message["payload"] as? [String: Any] {
                result = Payload(values: payload)
            } else {
                result = nil
            }
            DispatchQueue.main.async { receive(result?.values) }
        }
    }

    func sendFavoritesContext(_ payload: [String: Any], revision: Int,
                              receive: @escaping @MainActor @Sendable ([String: Any]?) -> Void) {
        let payload = Payload(values: payload)
        Self.queue.async {
            let reply = self.request({
                let request: [String: Any] = ["op": "favorites_context", "revision": revision,
                                              "payload": payload.values]
                guard JSONSerialization.isValidJSONObject(request),
                      let input = try? JSONSerialization.data(withJSONObject: request),
                      input.count <= Self.maxPageInputLength else { return nil }
                return input
            }, replyLimit: Self.maxPageReplyLength)
            let result: Payload?
            if let reply = reply,
               let message = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any],
               message["op"] as? String == "snapshot", message["revision"] as? Int == revision,
               let payload = message["payload"] as? [String: Any] {
                result = Payload(values: payload)
            } else {
                result = nil
            }
            DispatchQueue.main.async { receive(result?.values) }
        }
    }

    private func send(revision: Int, expecting: String, replyLimit: Int = maxJSONLength,
                      makeInput: @escaping @Sendable () -> Data?,
                      receive: @escaping @MainActor @Sendable ([String: Any]?) -> Void) {
        Self.queue.async {
            let reply = self.request(makeInput, replyLimit: replyLimit)
            DispatchQueue.main.async {
                guard let data = reply,
                      let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      message["op"] as? String == expecting, message["revision"] as? Int == revision else {
                    receive(nil)
                    return
                }
                receive(message["payload"] as? [String: Any])
            }
        }
    }

    private func request(_ makeInput: () -> Data?, replyLimit: Int = maxJSONLength) -> Data? {
        guard let symbols = Self.symbols, handle != 0, let input = makeInput() else { return nil }
        self.replyLimit = replyLimit
        defer { reply = .empty }
        let status = input.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            symbols.event(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
        guard status == 0, case .data(let data) = reply else { return nil }
        return data
    }

    func stop() {
        Self.queue.async {
            guard let symbols = Self.symbols, self.handle != 0 else { return }
            let status = symbols.stop(self.handle)
            guard status == 0 || status == 3 else {
                NSLog("MyDesk native core stop failed (%d)", status)
                return
            }
            self.handle = 0
            NSLog("MyDesk native core stopped")
            Unmanaged.passUnretained(self).release()
        }
    }
}
