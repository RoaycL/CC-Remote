import Foundation
import Darwin

@MainActor
final class MdNativeCore {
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
    private let navigate: (String, Int) -> Void
    private var connection: MdNativeCoreConnection?
    private var context: Context?
    private var requestedRevision: Int?
    private var snapshot: [String: Any]?
    private var displayedRevision: Int?
    private var failed = false
    private(set) var raw: [String: Any]?

    init(refresh: @escaping () -> Void, navigate: @escaping (String, Int) -> Void) {
        self.refresh = refresh
        self.navigate = navigate
    }

    deinit { connection?.stop() }

    func receive(_ state: [String: Any]) {
        raw = state
        guard state["on"] as? Bool == true else {
            retire()
            return
        }
        guard !failed else { return }
        guard state["blocked"] as? Bool == false, state["full"] == nil,
              let value = state["nativeCore"] else {
            context = nil
            snapshot = nil
            return
        }
        guard let next = Context(value) else {
            disable()
            return
        }
        if next == context { return }
        if let requestedRevision = requestedRevision, next.revision <= requestedRevision {
            disable()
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
                self.disable()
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
                disable()
            }
        }
        guard apply(state) else {
            close()
            return false
        }
        // A cover or shell-off report leaves the old sidebar views in place.
        if raw["on"] as? Bool == true, !(raw["full"] is [String: Any]) {
            displayedRevision = revision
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

    func activate(_ id: String, allowed: Bool) -> Bool {
        guard let revision = displayedRevision else { return false }
        guard allowed, let context = context, context.revision == revision, context.open,
              let connection = connection else { return true }
        connection.send("activate", revision: revision, payload: ["id": id],
                        expecting: "navigate") { [weak self, weak connection] payload in
            guard let self = self, let connection = connection, self.connection === connection,
                  self.context == context, self.displayedRevision == revision else { return }
            guard payload?["id"] as? String == id else {
                self.disable()
                self.refresh()
                return
            }
            self.navigate(id, revision)
        }
        return true
    }

    func close() {
        failed = true
        raw = nil
        retire()
    }

    private func disable() {
        failed = true
        retire()
    }

    private func retire() {
        connection?.stop()
        connection = nil
        context = nil
        requestedRevision = nil
        snapshot = nil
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
        let start: Start
        let event: Event
        let stop: Stop
    }

    private static let queue = DispatchQueue(label: "mydesk.native-core", qos: .userInitiated)
    private static let symbols: Symbols? = {
        let process = UnsafeMutableRawPointer(bitPattern: -2) // Darwin RTLD_DEFAULT
        guard let version = dlsym(process, "md_native_core_abi_version"),
              let start = dlsym(process, "md_native_core_start"),
              let event = dlsym(process, "md_native_core_event"),
              let stop = dlsym(process, "md_native_core_stop"),
              unsafeBitCast(version, to: Version.self)() == 1 else { return nil }
        return Symbols(start: unsafeBitCast(start, to: Start.self),
                       event: unsafeBitCast(event, to: Event.self),
                       stop: unsafeBitCast(stop, to: Stop.self))
    }()

    private enum Reply {
        case empty, invalid, data(Data)
    }

    private var handle: UInt64 = 0
    private var reply: Reply = .empty
    private static let callback: Callback = { handle, json, len, ctx in
        guard let ctx = ctx else { return }
        let connection = Unmanaged<MdNativeCoreConnection>.fromOpaque(ctx).takeUnretainedValue()
        guard case .empty = connection.reply, handle != 0, handle == connection.handle,
              let json = json, len > 0, len <= 16 * 1024 else {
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
            if symbols.start(Self.callback, context.toOpaque(), &handle) == 0, handle != 0 {
                self.handle = handle
            } else {
                context.release()
            }
        }
    }

    func send(_ op: String, revision: Int, payload: [String: any Sendable], expecting: String,
              receive: @escaping @MainActor @Sendable ([String: Any]?) -> Void) {
        Self.queue.async {
            let reply = self.request(op, revision: revision, payload: payload)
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

    private func request(_ op: String, revision: Int, payload: [String: any Sendable]) -> Data? {
        guard let symbols = Self.symbols, handle != 0,
              let input = try? JSONSerialization.data(withJSONObject: [
                "op": op, "revision": revision, "payload": payload,
              ]) else { return nil }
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
            Unmanaged.passUnretained(self).release()
        }
    }
}
