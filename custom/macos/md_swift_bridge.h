/*
 * md_swift_bridge.h
 *
 * C-ABI prototype header for a future native macOS (SwiftUI) main window to
 * call directly into librustdesk without going through Flutter/Dart.
 *
 * Implemented in: custom/md_swift_bridge.rs (macOS-only).
 * Not wired into the Xcode / Swift build yet.
 */

#ifndef MD_SWIFT_BRIDGE_H
#define MD_SWIFT_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Returns the bridge ABI / protocol version (currently 1).
 * Safe to call from any thread at any time.
 */
uint32_t md_bridge_version(void);

/**
 * Synchronous JSON-RPC call into Rust.
 *
 * Parameters:
 *   method    - Required NUL-terminated UTF-8 method name.
 *   args_json - Optional NUL-terminated UTF-8 JSON object string; NULL or empty
 *               is treated as `{}` for methods without required arguments.
 *
 * Supported methods (prototype):
 *   - "my_id"            args: none                         -> {"ok": "<id>"}
 *   - "app_version"      args: none                         -> {"ok": "<version>"}
 *   - "online_state"     args: none                         -> {"ok": {"status_num": n, "online": bool}}
 *                        (current UI_STATUS snapshot; same value published by
 *                         "online_state" events so late subscribers can read it
 *                         immediately)
 *   - "peers"            args: none                         -> {"ok": {"recent": [...], "favorites": [...]}}
 *                                                              each peer: {
 *                                                                "id", "alias", "platform",
 *                                                                "hostname", "username", "favorite",
 *                                                                "online"?
 *                                                              }
 *                                                              (PeerConfig stores no last-connected
 *                                                               timestamp; `recent` is ordered
 *                                                               newest-first by peer config mtime.)
 *   - "set_alias"        args: {"id": "...", "alias": "..."} -> {"ok": true}
 *   - "set_favorite"     args: {"id": "...", "favorite": bool} -> {"ok": true}
 *   - "remove_peer"      args: {"id": "..."}                -> {"ok": true}
 *   - "query_onlines"    args: {"ids": ["..."]}             -> {"ok": true}
 *                        (non-blocking; up to 20 valid distinct ids per batch,
 *                         merged while a query is pending; the answer arrives
 *                         as a "peers_online" event)
 *   - "account"          args: none                         -> {"ok": {"logged_in": bool, "username": "...", "display_name": "..."}}
 *                        (never exposes access tokens or authorization headers)
 *   - "query_account_devices"
 *                        args: none                         -> {"ok": true}
 *                        (non-blocking; at most one request in flight, with
 *                         concurrent calls coalesced; fetches GET /api/peers
 *                         with pageSize=100, <=100 pages, filtered to the
 *                         signed-in user; result arrives as an
 *                         "account_devices" event)
 *   - "get_option"       args: {"key": "..."}               -> {"ok": "<value>"}
 *   - "get_local_option" args: {"key": "..."}               -> {"ok": "<value>"}
 *   - "set_local_option" args: {"key", "value"}             -> {"ok": true}
 *
 * Security & persistence notes:
 *   - Option keys containing password/passwd/token/key/secret/pk/salt/2fa/totp
 *     (case-insensitive) are rejected for both reads and writes.
 *   - set_local_option only allows non-secret "md-*" keys (excluding PIN-locked
 *     keys such as "md-virtual-display") and an explicit UI-only allow-list
 *     (lang, theme, peer-*, tab/update UI flags).
 *   - set_local_option uses fallible persistence and reads back the stored
 *     value after writing; it returns {"error": "..."} if the option is fixed /
 *     overridden, disk persistence fails, or the read-back value differs.
 *   - peers excludes password hashes, trusted-device tokens, and raw option
 *     maps. New display fields (hostname, username, favorite) are additive and
 *     keep ABI version 1 backward-compatible.
 *   - set_alias, set_favorite, and remove_peer validate `id` using upstream's
 *     peer ID rule (non-empty, <=253 bytes, no control/whitespace/forbidden
 *     path characters, not "." or "..") and return {"error": "..."} on failure.
 *   - set_alias trims whitespace, allows "" to clear the alias, rejects control
 *     characters, enforces a 64-character cap, and persists fallibly via
 *     PeerConfig::try_set_alias. Returns {"error": "peer has no local config"}
 *     if the peer has no persisted local config or has an empty platform (e.g.
 *     a LAN-only favorite whose PeerConfig would otherwise be discarded by
 *     PeerConfig::batch_peers).
 *   - set_favorite performs one atomic read-modify-write under LocalConfig's
 *     process-wide write lock (LocalConfig::try_update_fav), preserving
 *     existing favorite order (appends when adding, removes in place when
 *     clearing) and updating the in-memory cache only after disk persistence
 *     succeeds. Known cross-UI window: Flutter still reads the list via
 *     get_fav and writes the whole list back via store_fav, so a Swift
 *     set_favorite racing between Dart's read and write can still be
 *     overwritten by Flutter's whole-list store.
 *   - remove_peer removes only the peer's recent config entry via fallible
 *     PeerConfig::try_remove (idempotent if already absent; returns
 *     {"error": "..."} on I/O failure); it does not delete favorites or other
 *     records.
 *   - set_alias, set_favorite, and remove_peer emit {"type":"peers_changed"}
 *     to the registered event callback only after persistence succeeds.
 *   - account reads local account metadata only and never returns access
 *     tokens or HTTP headers; query_account_devices never logs tokens or URLs
 *     with credentials.
 *   - No connection-starting methods are exposed in this prototype.
 *
 * Blocking, timeouts & panic behavior:
 *   - app_version / online_state / query_onlines / query_account_devices:
 *     non-blocking (online_state reads an in-memory mutex).
 *   - get_option / get_local_option / account: in-memory lock read (first call
 *     in a process may perform a synchronous local config file load, typically
 *     <10ms).
 *   - peers / set_local_option / set_alias / set_favorite / remove_peer:
 *     synchronous local config disk I/O (typically milliseconds; bounded by
 *     filesystem I/O).
 *   - my_id: runs on a dedicated non-Tokio bridge worker thread so calling it
 *     from inside an active Tokio runtime never triggers a nested-runtime
 *     panic. It performs up to two local IPC requests (~2s internal timeout
 *     each) with local config fallback, bounded by a 5-second worker timeout
 *     (returns {"error": "...timed out..."} on timeout).
 *   - Callers on the macOS main thread should dispatch blocking methods
 *     (my_id, peers, set_local_option, set_alias, set_favorite, remove_peer,
 *     and first-call option reads) onto a background queue.
 *   - Release builds compile with panic = 'abort', so panics cannot be caught
 *     across FFI in release; unwind profiles (debug/test) catch panics and
 *     return {"error": "internal panic"}.
 *
 * Return value & ownership:
 *   Returns a newly allocated NUL-terminated UTF-8 JSON string containing
 *   either {"ok": ...} or {"error": "..."}. Never unwinds across FFI.
 *   The caller MUST release non-NULL results with md_bridge_free().
 */
char *md_bridge_call(const char *method, const char *args_json);

/**
 * Frees a string previously returned by md_bridge_call().
 * Passing NULL is a safe no-op. Do not double-free.
 */
void md_bridge_free(char *ptr);

/**
 * Event callback signature.
 *
 * Parameters:
 *   event_json - NUL-terminated UTF-8 JSON object describing the event
 *                (e.g. {"type":"peers_changed"} or
 *                 {"type":"online_state","status_num":1,"online":true} or
 *                 {"type":"peers_online","onlines":[...],"offlines":[...]} or
 *                 {"type":"peers_online","error":"..."} or
 *                 {"type":"account_devices","devices":[{"id","alias","hostname","username","platform","online"?}]} or
 *                 {"type":"account_devices","error":"..."}).
 *                Borrowed ONLY for the duration of the callback; copy before
 *                returning or hopping to another thread.
 *   ctx        - Opaque pointer supplied to md_bridge_set_callback().
 *
 * Threading:
 *   Callbacks may be invoked on arbitrary Rust background threads. Always copy
 *   event_json immediately and dispatch UI work onto DispatchQueue.main.
 */
typedef void (*md_bridge_event_cb)(const char *event_json, void *ctx);

/**
 * Registers (or replaces) the single global event callback.
 * Pass cb = NULL (and ctx = NULL) to unregister.
 *
 * Quiescence & re-entrancy contract:
 *   - The global slot is updated immediately so no new event delivery will
 *     observe the previous (cb, ctx).
 *   - When called from any thread NOT currently executing an event callback,
 *     this function blocks until all previously started deliveries of earlier
 *     registrations have returned. Once it returns, the old (cb, ctx) will
 *     never be invoked again and ctx may be safely freed.
 *   - When called re-entrantly from inside an event callback on the callback
 *     thread, the slot is updated immediately without waiting for in-flight
 *     deliveries so it never deadlocks. Callers that need to free ctx must do
 *     so only after returning from the callback (and, if concurrent emitters
 *     may have been active, after a subsequent non-re-entrant
 *     md_bridge_set_callback(NULL, NULL)).
 *   - Do not synchronously wait inside an event callback on another thread
 *     that calls md_bridge_set_callback(), as that would deadlock the drain.
 *
 * Event sources (custom/md_bridge_events.rs, custom/md_bridge_onlines.rs,
 * custom/md_bridge_account.rs):
 *   online_state on main-process rendezvous status transitions;
 *   peers_changed after favorites writes, relay favorites refreshes and peer
 *   config file changes (coalesced, 250 ms quiet window), and after the
 *   bridge's own peer write methods; peers_online after query_onlines;
 *   account_devices after query_account_devices.
 */
void md_bridge_set_callback(md_bridge_event_cb cb, void *ctx);

#ifdef __cplusplus
}
#endif

/*
 * ---------------------------------------------------------------------------
 * Swift usage example (for future bridging header integration)
 * ---------------------------------------------------------------------------
 *
 * import Foundation
 *
 * final class MdRustBridge {
 *     static let shared = MdRustBridge()
 *
 *     var onEvent: (([String: Any]) -> Void)?
 *
 *     func version() -> UInt32 {
 *         md_bridge_version()
 *     }
 *
 *     func call(_ method: String, args: [String: Any]? = nil) throws -> Any {
 *         let argsString: String?
 *         if let args {
 *             let data = try JSONSerialization.data(withJSONObject: args)
 *             argsString = String(data: data, encoding: .utf8)
 *         } else {
 *             argsString = nil
 *         }
 *
 *         let rawPtr: UnsafeMutablePointer<CChar>? = method.withCString { cMethod in
 *             if let argsString {
 *                 return argsString.withCString { cArgs in
 *                     md_bridge_call(cMethod, cArgs)
 *                 }
 *             }
 *             return md_bridge_call(cMethod, nil)
 *         }
 *
 *         guard let rawPtr else {
 *             throw NSError(domain: "MdRustBridge", code: -1)
 *         }
 *         defer { md_bridge_free(rawPtr) }
 *
 *         let payload = String(cString: rawPtr)
 *         let obj = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
 *         if let err = obj?["error"] as? String {
 *             throw NSError(domain: "MdRustBridge", code: 1,
 *                           userInfo: [NSLocalizedDescriptionKey: err])
 *         }
 *         return obj?["ok"] ?? NSNull()
 *     }
 *
 *     func startListening() {
 *         let ctx = Unmanaged.passUnretained(self).toOpaque()
 *         md_bridge_set_callback({ rawJson, rawCtx in
 *             guard let rawJson, let rawCtx else { return }
 *             // Copy borrowed C string before leaving the callback.
 *             let text = String(cString: rawJson)
 *             let bridge = Unmanaged<MdRustBridge>.fromOpaque(rawCtx).takeUnretainedValue()
 *             DispatchQueue.main.async {
 *                 guard let data = text.data(using: .utf8),
 *                       let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
 *                     return
 *                 }
 *                 bridge.onEvent?(event)
 *             }
 *         }, ctx)
 *     }
 *
 *     func stopListening() {
 *         md_bridge_set_callback(nil, nil)
 *     }
 * }
 *
 * // Example calls:
 * // let myId = try MdRustBridge.shared.call("my_id") as? String
 * // let ver = try MdRustBridge.shared.call("app_version") as? String
 * // let lang = try MdRustBridge.shared.call("get_local_option", args: ["key": "lang"]) as? String
 * // _ = try MdRustBridge.shared.call("set_local_option", args: ["key": "md-sidebar-width", "value": "240"])
 * // let peers = try MdRustBridge.shared.call("peers") as? [String: Any]
 * // _ = try MdRustBridge.shared.call("set_alias", args: ["id": "123456789", "alias": "Office Mac"])
 * // _ = try MdRustBridge.shared.call("set_favorite", args: ["id": "123456789", "favorite": true])
 * // _ = try MdRustBridge.shared.call("remove_peer", args: ["id": "123456789"])
 */

#endif /* MD_SWIFT_BRIDGE_H */
