import Darwin
import Foundation

public enum MdBridgeError: Error, Equatable, CustomStringConvertible {
    case bridge(String)
    case decode(String)
    case nullResult
    case unavailable

    public var description: String {
        switch self {
        case .bridge(let message):
            return "MdBridgeError.bridge(\(message))"
        case .decode(let message):
            return "MdBridgeError.decode(\(message))"
        case .nullResult:
            return "MdBridgeError.nullResult"
        case .unavailable:
            return "MdBridgeError.unavailable"
        }
    }
}

public struct MdBridgePeer: Codable, Equatable, Hashable {
    public let id: String
    public let alias: String
    public let platform: String
    public let online: Bool?
    public let hostname: String?
    public let username: String?
    public let favorite: Bool?

    public init(
        id: String,
        alias: String,
        platform: String,
        online: Bool? = nil,
        hostname: String? = nil,
        username: String? = nil,
        favorite: Bool? = nil
    ) {
        self.id = id
        self.alias = alias
        self.platform = platform
        self.online = online
        self.hostname = hostname
        self.username = username
        self.favorite = favorite
    }
}

public struct MdBridgePeers: Codable, Equatable {
    public let recent: [MdBridgePeer]
    public let favorites: [MdBridgePeer]

    public init(recent: [MdBridgePeer], favorites: [MdBridgePeer]) {
        self.recent = recent
        self.favorites = favorites
    }
}

public struct MdBridgeAccount: Codable, Equatable {
    public let loggedIn: Bool
    public let username: String
    public let displayName: String

    public init(loggedIn: Bool, username: String, displayName: String) {
        self.loggedIn = loggedIn
        self.username = username
        self.displayName = displayName
    }

    private enum CodingKeys: String, CodingKey {
        case loggedIn = "logged_in"
        case username
        case displayName = "display_name"
    }
}

public struct MdBridgeOnlineState: Codable, Equatable {
    public let statusNum: Int32
    public let online: Bool

    public init(statusNum: Int32, online: Bool) {
        self.statusNum = statusNum
        self.online = online
    }

    private enum CodingKeys: String, CodingKey {
        case statusNum = "status_num"
        case online
    }
}

public struct MdBridgeFileTransferSession: Decodable, Equatable {
    public let sessionID: UUID
    public let peerID: String

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case peerID = "peer_id"
    }
}

public struct MdBridgeFileEntry: Decodable, Equatable {
    public let entryType: Int32
    public let name: String
    public let size: UInt64
    public let modifiedTime: UInt64

    private enum CodingKeys: String, CodingKey {
        case entryType = "entry_type"
        case name, size
        case modifiedTime = "modified_time"
    }
}

public struct MdBridgeFileDirectory: Decodable, Equatable {
    public let path: String
    public let entries: [MdBridgeFileEntry]
}

public enum MdBridgeEvent: Equatable {
    case peersChanged
    case onlineState(statusNum: Int32, online: Bool)
    /// Result of `queryOnlines`: ids reported online/offline, or an error.
    case peersOnline(onlines: [String], offlines: [String], error: String?)
    /// Result of `queryAccountDevices`: signed-in account's devices or an error.
    case accountDevices(devices: [MdBridgePeer], error: String?)
    case fileTransferLocalDirectory(requestID: UUID, directory: MdBridgeFileDirectory)
    case fileTransferLocalDirectoryError(requestID: UUID, message: String)
    case unknown(type: String, rawJSON: String)

    static func decode(from rawJSON: String) -> MdBridgeEvent? {
        guard let data = rawJSON.data(using: .utf8) else {
            return nil
        }
        let decoder = JSONDecoder()
        struct TypeHeader: Decodable {
            let type: String
        }
        struct ErrorPayload: Decodable {
            let error: String
        }
        struct OnlineStatePayload: Decodable {
            let statusNum: Int32
            let online: Bool

            private enum CodingKeys: String, CodingKey {
                case statusNum = "status_num"
                case online
            }
        }
        struct PeersOnlinePayload: Decodable {
            let onlines: [String]
            let offlines: [String]
        }
        struct AccountDevicesPayload: Decodable {
            let devices: [MdBridgePeer]
        }
        struct FileTransferLocalDirectoryPayload: Decodable {
            let requestID: UUID
            let directory: MdBridgeFileDirectory?
            let error: String?

            private enum CodingKeys: String, CodingKey {
                case requestID = "request_id"
                case directory, error
            }
        }

        guard let header = try? decoder.decode(TypeHeader.self, from: data) else {
            return nil
        }
        switch header.type {
        case "peers_changed":
            return .peersChanged
        case "online_state":
            guard let payload = try? decoder.decode(OnlineStatePayload.self, from: data) else {
                return nil
            }
            return .onlineState(statusNum: payload.statusNum, online: payload.online)
        case "peers_online":
            if let errPayload = try? decoder.decode(ErrorPayload.self, from: data) {
                return .peersOnline(onlines: [], offlines: [], error: errPayload.error)
            }
            guard let payload = try? decoder.decode(PeersOnlinePayload.self, from: data) else {
                return nil
            }
            return .peersOnline(onlines: payload.onlines, offlines: payload.offlines, error: nil)
        case "account_devices":
            if let errPayload = try? decoder.decode(ErrorPayload.self, from: data) {
                return .accountDevices(devices: [], error: errPayload.error)
            }
            guard let payload = try? decoder.decode(AccountDevicesPayload.self, from: data) else {
                return nil
            }
            return .accountDevices(devices: payload.devices, error: nil)
        case "file_transfer_local_directory":
            guard let payload = try? decoder.decode(FileTransferLocalDirectoryPayload.self, from: data) else {
                return nil
            }
            switch (payload.directory, payload.error) {
            case let (directory?, nil):
                return .fileTransferLocalDirectory(requestID: payload.requestID, directory: directory)
            case let (nil, error?):
                return .fileTransferLocalDirectoryError(requestID: payload.requestID, message: error)
            default:
                return nil
            }
        default:
            return .unknown(type: header.type, rawJSON: rawJSON)
        }
    }
}

/// Swift wrapper over the macOS C-ABI bridge (`custom/macos/md_swift_bridge.h`).
///
/// Exposed as a single shared instance (`MdBridge.shared`) matching Rust's
/// single global callback slot. The stage 2 handler and per-window observers
/// share that slot, which is unregistered when the last listener leaves.
///
/// Blocking note: `myId()` runs IPC on Rust's dedicated bridge worker with a 5s
/// timeout; `peers()`, `setLocalOption(_:_:)`, `setAlias(_:_:)`,
/// `setFavorite(_:_:)`, and `removePeer(_:)` perform synchronous local disk
/// I/O; first-call `option(_:)` / `localOption(_:)` / `account()` may load
/// local config from disk; `onlineState()`, `queryOnlines(_:)`, and
/// `queryAccountDevices()` are non-blocking. Dispatch blocking calls off the
/// main thread in UI code.
public final class MdBridge {
    public static let shared = MdBridge()

    private typealias Version = @convention(c) () -> UInt32
    private typealias Call = @convention(c) (
        UnsafePointer<CChar>?, UnsafePointer<CChar>?
    ) -> UnsafeMutablePointer<CChar>?
    private typealias Free = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
    private typealias Callback = @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void
    private typealias SetCallback = @convention(c) (Callback?, UnsafeMutableRawPointer?) -> Void

    private struct Symbols {
        let version: UInt32
        let call: Call
        let free: Free
        let setCallback: SetCallback
    }

    private static let symbols: Symbols? = {
        // Darwin's RTLD_DEFAULT is a pointer-valued C macro.
        let process = UnsafeMutableRawPointer(bitPattern: -2)
        guard let version = dlsym(process, "md_bridge_version"),
              let call = dlsym(process, "md_bridge_call"),
              let free = dlsym(process, "md_bridge_free"),
              let setCallback = dlsym(process, "md_bridge_set_callback") else { return nil }
        let abi = unsafeBitCast(version, to: Version.self)()
        guard abi == 1 else { return nil }
        return Symbols(version: abi, call: unsafeBitCast(call, to: Call.self),
                       free: unsafeBitCast(free, to: Free.self),
                       setCallback: unsafeBitCast(setCallback, to: SetCallback.self))
    }()

    public static var isAvailable: Bool { symbols != nil }
    public static var version: UInt32 { symbols?.version ?? 0 }

    private let lock = NSLock()
    private var eventHandler: ((MdBridgeEvent) -> Void)?
    private var eventObservers: [UUID: (MdBridgeEvent) -> Void] = [:]
    private var isCallbackRegistered = false

    public var onEvent: ((MdBridgeEvent) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return eventHandler
        }
        set {
            lock.lock()
            eventHandler = newValue
            updateCallbackRegistration()
            lock.unlock()
        }
    }

    @discardableResult
    public func addEventObserver(_ observer: @escaping (MdBridgeEvent) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        eventObservers[id] = observer
        updateCallbackRegistration()
        lock.unlock()
        return id
    }

    public func removeEventObserver(_ id: UUID) {
        lock.lock()
        eventObservers.removeValue(forKey: id)
        updateCallbackRegistration()
        lock.unlock()
    }

    private func updateCallbackRegistration() {
        guard let symbols = Self.symbols else { return }
        let needed = eventHandler != nil || !eventObservers.isEmpty
        guard needed != isCallbackRegistered else { return }
        isCallbackRegistered = needed
        if needed {
            let ctx = Unmanaged.passUnretained(self).toOpaque()
            symbols.setCallback(MdBridge.eventTrampoline, ctx)
        } else {
            symbols.setCallback(nil, nil)
        }
    }

    /// One instance only: the Rust side has a single global callback slot, and
    /// the callback context is unretained (the shared instance lives forever).
    private init() {}

    deinit {
        lock.lock()
        let wasRegistered = isCallbackRegistered
        isCallbackRegistered = false
        eventHandler = nil
        if wasRegistered {
            Self.symbols?.setCallback(nil, nil)
        }
        lock.unlock()
    }

    public func myId() throws -> String {
        try call("my_id")
    }

    public func appVersion() throws -> String {
        try call("app_version")
    }

    /// Returns the current rendezvous online status snapshot (same `UI_STATUS`
    /// value published by `.onlineState` events). Non-blocking in-memory read.
    public func onlineState() throws -> MdBridgeOnlineState {
        try call("online_state")
    }

    public func peers() throws -> MdBridgePeers {
        try call("peers")
    }

    /// Returns the signed-in account summary (never the access token or
    /// authorization headers).
    public func account() throws -> MdBridgeAccount {
        try call("account")
    }

    /// Starts an asynchronous fetch of the signed-in account's devices without
    /// blocking; the result arrives later as `MdBridgeEvent.accountDevices`.
    /// Concurrent calls while a request is already in flight are coalesced.
    public func queryAccountDevices() throws {
        let ok: Bool = try call("query_account_devices")
        if !ok {
            throw MdBridgeError.decode("query_account_devices returned ok=false")
        }
    }

    /// Sets or clears (`""`) a peer's local alias (trimmed, up to 64
    /// characters, no control characters). Throws `MdBridgeError.bridge` if the
    /// peer has no persisted local config (e.g. a LAN-only favorite) or disk
    /// persistence fails. Emits `.peersChanged` only after persistence succeeds.
    public func setAlias(_ id: String, _ alias: String) throws {
        let ok: Bool = try call("set_alias", args: SetAliasArgs(id: id, alias: alias))
        if !ok {
            throw MdBridgeError.decode("set_alias returned ok=false")
        }
    }

    /// Atomically adds or removes a peer from the local favorites list while
    /// preserving existing order. Updates the in-memory cache and emits
    /// `.peersChanged` only after disk persistence succeeds.
    public func setFavorite(_ id: String, _ favorite: Bool) throws {
        let ok: Bool = try call("set_favorite", args: SetFavoriteArgs(id: id, favorite: favorite))
        if !ok {
            throw MdBridgeError.decode("set_favorite returned ok=false")
        }
    }

    /// Asks for the online state of up to 20 peers without blocking; the
    /// answer arrives later as `MdBridgeEvent.peersOnline`.
    public func queryOnlines(_ ids: [String]) throws {
        let ok: Bool = try call("query_onlines", args: QueryOnlinesArgs(ids: ids))
        if !ok {
            throw MdBridgeError.decode("query_onlines returned ok=false")
        }
    }

    /// Removes a peer from the local recent list (matching the UI's remove from
    /// recent; does not delete favorites or other records). Throws
    /// `MdBridgeError.bridge` if deletion fails, and emits `.peersChanged` only
    /// after success.
    public func removePeer(_ id: String) throws {
        let ok: Bool = try call("remove_peer", args: PeerIdArgs(id: id))
        if !ok {
            throw MdBridgeError.decode("remove_peer returned ok=false")
        }
    }

    public func option(_ key: String) throws -> String {
        try call("get_option", args: KeyArgs(key: key))
    }

    public func localOption(_ key: String) throws -> String {
        try call("get_local_option", args: KeyArgs(key: key))
    }

    /// Writes an allow-listed local option, persists it to disk, and verifies
    /// the stored value on read-back. Throws `MdBridgeError.bridge` if the key
    /// is forbidden/locked/not writable, fixed/overridden, failed to persist,
    /// or did not update to the requested value.
    public func setLocalOption(_ key: String, _ value: String) throws {
        let ok: Bool = try call("set_local_option", args: SetLocalOptionArgs(key: key, value: value))
        if !ok {
            throw MdBridgeError.decode("set_local_option returned ok=false")
        }
    }

    public static let fileTransferBridgeOption = "md-native-file-transfer-bridge"

    func openFileTransferWindow(_ id: UUID) throws {
        try setFileTransferWindow(id, open: true)
    }

    func closeFileTransferWindow(_ id: UUID) throws {
        try setFileTransferWindow(id, open: false)
    }

    private func setFileTransferWindow(_ id: UUID, open: Bool) throws {
        let ok: Bool = try call("file_transfer_window", args: FileTransferWindowArgs(
            windowID: id, open: open
        ))
        if !ok { throw MdBridgeError.decode("file_transfer_window returned ok=false") }
    }

    private struct FileTransferWindowArgs: Encodable {
        let windowID: UUID
        let open: Bool

        private enum CodingKeys: String, CodingKey {
            case windowID = "window_id"
            case open
        }
    }

    public func fileTransferSessions() throws -> [MdBridgeFileTransferSession] {
        try call("file_transfer_sessions")
    }

    /// Register the request ID with the event consumer before submitting it.
    public func requestFileTransferLocalDirectory(
        requestID: UUID, path: String, includeHidden: Bool, windowID: UUID? = nil
    ) throws {
        let args = LocalDirectoryArgs(requestID: requestID, path: path, includeHidden: includeHidden,
                                      windowID: windowID)
        let ok: Bool = try call("file_transfer_read_local_directory", args: args)
        if !ok {
            throw MdBridgeError.decode("file_transfer_read_local_directory returned ok=false")
        }
    }

    private struct LocalDirectoryArgs: Encodable {
        let requestID: UUID
        let path: String
        let includeHidden: Bool
        let windowID: UUID?

        private enum CodingKeys: String, CodingKey {
            case requestID = "request_id"
            case path
            case includeHidden = "include_hidden"
            case windowID = "window_id"
        }
    }

    private struct KeyArgs: Encodable {
        let key: String
    }

    private struct SetLocalOptionArgs: Encodable {
        let key: String
        let value: String
    }

    private struct PeerIdArgs: Encodable {
        let id: String
    }

    private struct QueryOnlinesArgs: Encodable {
        let ids: [String]
    }

    private struct SetAliasArgs: Encodable {
        let id: String
        let alias: String
    }

    private struct SetFavoriteArgs: Encodable {
        let id: String
        let favorite: Bool
    }

    private struct ResponseEnvelope<T: Decodable>: Decodable {
        let ok: T?
        let error: String?
    }

    private func call<T: Decodable>(_ method: String) throws -> T {
        let data = try invokeRaw(method, argsJSON: nil)
        return try decodeResponse(data)
    }

    private func call<T: Decodable, Args: Encodable>(_ method: String, args: Args) throws -> T {
        let encoded: Data
        do {
            encoded = try JSONEncoder().encode(args)
        } catch {
            throw MdBridgeError.decode("failed to encode arguments for \(method): \(error)")
        }
        guard let argsJSON = String(data: encoded, encoding: .utf8) else {
            throw MdBridgeError.decode("failed to convert encoded arguments for \(method) to UTF-8")
        }
        let data = try invokeRaw(method, argsJSON: argsJSON)
        return try decodeResponse(data)
    }

    private func invokeRaw(_ method: String, argsJSON: String?) throws -> Data {
        guard let symbols = Self.symbols else { throw MdBridgeError.unavailable }
        let rawPtr: UnsafeMutablePointer<CChar>? = method.withCString { cMethod in
            if let argsJSON = argsJSON {
                return argsJSON.withCString { cArgs in
                    symbols.call(cMethod, cArgs)
                }
            }
            return symbols.call(cMethod, nil)
        }
        guard let rawPtr = rawPtr else {
            throw MdBridgeError.nullResult
        }
        defer { symbols.free(rawPtr) }
        return Data(String(cString: rawPtr).utf8)
    }

    private func decodeResponse<T: Decodable>(_ data: Data) throws -> T {
        let envelope: ResponseEnvelope<T>
        do {
            envelope = try JSONDecoder().decode(ResponseEnvelope<T>.self, from: data)
        } catch {
            throw MdBridgeError.decode("failed to decode bridge response: \(error)")
        }
        if let errorMessage = envelope.error {
            throw MdBridgeError.bridge(errorMessage)
        }
        guard let ok = envelope.ok else {
            throw MdBridgeError.decode("bridge response contained neither 'ok' nor 'error'")
        }
        return ok
    }

    private func currentEventHandlers() -> [(MdBridgeEvent) -> Void] {
        lock.lock()
        defer { lock.unlock() }
        return [eventHandler].compactMap { $0 } + Array(eventObservers.values)
    }

    private static let eventTrampoline: @convention(c) (
        UnsafePointer<CChar>?,
        UnsafeMutableRawPointer?
    ) -> Void = { rawJSON, rawCtx in
        guard let rawJSON = rawJSON, let rawCtx = rawCtx else {
            return
        }
        let text = String(cString: rawJSON)
        guard let event = MdBridgeEvent.decode(from: text) else {
            return
        }
        let bridge = Unmanaged<MdBridge>.fromOpaque(rawCtx).takeUnretainedValue()
        DispatchQueue.main.async { [weak bridge] in
            guard let bridge = bridge else { return }
            for handler in bridge.currentEventHandlers() { handler(event) }
        }
    }
}

/// Calls are serialized by the Rust side and `lock`; safe to share across queues.
extension MdBridge: @unchecked Sendable {}
