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
 *   - "my_id"            args: none              -> {"ok": "<id>"}
 *   - "app_version"      args: none              -> {"ok": "<version>"}
 *   - "peers"            args: none              -> {"ok": {"recent": [...], "favorites": [...]}}
 *                                                   each peer: {"id", "alias", "platform", "online"?}
 *   - "get_option"       args: {"key": "..."}    -> {"ok": "<value>"}
 *   - "get_local_option" args: {"key": "..."}    -> {"ok": "<value>"}
 *   - "set_local_option" args: {"key", "value"}  -> {"ok": true}
 *
 * Security notes:
 *   - Option keys containing password/passwd/token/key/secret/pk/salt/2fa/totp
 *     (case-insensitive) are rejected for both reads and writes.
 *   - set_local_option only allows non-secret "md-*" keys and an explicit
 *     UI-only allow-list (lang, theme, peer-*, tab/update UI flags).
 *   - No connection-starting methods are exposed in this prototype.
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
 *                 {"type":"online_state","status_num":1,"online":true}).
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
 * Prototype note:
 *   In this prototype no upstream runtime sites emit events yet (keeping
 *   upstream diffs to a single module line in src/lib.rs). Stage 2 will hook
 *   emit_online_state() into src/ui_interface.rs and emit_peers_changed() into
 *   peer/favorite mutation paths.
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
 */

#endif /* MD_SWIFT_BRIDGE_H */
