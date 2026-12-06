import Foundation

private func maskId(_ id: String) -> String {
    if id.isEmpty {
        return "<empty>"
    }
    if id.count <= 3 {
        return String(repeating: "*", count: id.count)
    }
    let maskedPrefix = String(repeating: "*", count: id.count - 3)
    return maskedPrefix + String(id.suffix(3))
}

private func formatOptionalValue(_ value: String) -> String {
    value.isEmpty ? "<empty>" : value
}

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    exit(1)
}

let bridge = MdBridge.shared

let abiVersion = MdBridge.version
// The direct reference keeps the smoke executable's dylib dependency live.
guard MdBridge.isAvailable, abiVersion == 1, md_bridge_version() == abiVersion else {
    fail("unexpected md_bridge_version: \(abiVersion)")
}
print("md_bridge_version: \(abiVersion)")

// Exercise callback registration and unregistration without starting services.
bridge.onEvent = { _ in }
bridge.onEvent = nil
print("event_callback: registered and cleared")

do {
    let myId = try bridge.myId()
    print("my_id: \(maskId(myId)) (len=\(myId.count))")
} catch {
    fail("myId() threw unexpected error: \(error)")
}

do {
    let appVersion = try bridge.appVersion()
    guard !appVersion.isEmpty else {
        fail("appVersion() returned empty string")
    }
    print("app_version: \(appVersion)")
} catch {
    fail("appVersion() threw unexpected error: \(error)")
}

do {
    let state = try bridge.onlineState()
    guard state.online == (state.statusNum == 1) else {
        fail("onlineState() invariant mismatch: status_num=\(state.statusNum) online=\(state.online)")
    }
    print("online_state: status_num=\(state.statusNum) online=\(state.online)")
} catch {
    fail("onlineState() threw unexpected error: \(error)")
}

do {
    let peers = try bridge.peers()
    guard peers.recent.allSatisfy({ $0.hostname != nil && $0.username != nil && $0.favorite != nil }),
          peers.favorites.allSatisfy({ $0.hostname != nil && $0.username != nil && $0.favorite == true }) else {
        fail("peers() returned entries missing expected display fields")
    }
    print("peers: recent=\(peers.recent.count) favorites=\(peers.favorites.count)")
} catch {
    fail("peers() threw unexpected error: \(error)")
}

// Verify backward-compatible MdBridgePeer JSON decoding (old and new payloads) in memory.
do {
    let decoder = JSONDecoder()
    let legacyJSON = Data("{\"id\":\"111222333\",\"alias\":\"a\",\"platform\":\"Mac OS\"}".utf8)
    let legacyPeer = try decoder.decode(MdBridgePeer.self, from: legacyJSON)
    guard legacyPeer.hostname == nil, legacyPeer.username == nil, legacyPeer.favorite == nil, legacyPeer.online == nil else {
        fail("legacy MdBridgePeer decode unexpectedly populated optional fields")
    }

    let extendedJSON = Data("{\"id\":\"111222333\",\"alias\":\"a\",\"platform\":\"Mac OS\",\"hostname\":\"h\",\"username\":\"u\",\"favorite\":true,\"online\":false}".utf8)
    let extendedPeer = try decoder.decode(MdBridgePeer.self, from: extendedJSON)
    guard extendedPeer.hostname == "h", extendedPeer.username == "u", extendedPeer.favorite == true, extendedPeer.online == false else {
        fail("extended MdBridgePeer decode mismatch")
    }
    print("peer_decode_compat: ok (legacy + extended)")
} catch {
    fail("MdBridgePeer compatibility decode failed: \(error)")
}

// Read-only account check (no network request; print booleans only).
do {
    let account = try bridge.account()
    if !account.loggedIn && (!account.username.isEmpty || !account.displayName.isEmpty) {
        fail("account() returned user fields while logged_in is false")
    }
    print("account: logged_in=\(account.loggedIn ? "yes" : "no")")
} catch {
    fail("account() threw unexpected error: \(error)")
}

// Verify event decoding (peers_online success/error, account_devices success/error,
// online_state, peers_changed, unknown events with unexpected field types, malformed events) in memory.
do {
    guard case .peersChanged? = MdBridgeEvent.decode(from: "{\"type\":\"peers_changed\"}") else {
        fail("peers_changed event decode mismatch")
    }
    guard case .onlineState(let statusNum, let online)? = MdBridgeEvent.decode(
        from: "{\"type\":\"online_state\",\"status_num\":1,\"online\":true}"
    ), statusNum == 1, online == true else {
        fail("online_state event decode mismatch")
    }

    let peersOnlineOK = "{\"type\":\"peers_online\",\"onlines\":[\"111222333\"],\"offlines\":[\"444555666\"]}"
    guard case .peersOnline(let onlines, let offlines, let onlineErr)? = MdBridgeEvent.decode(from: peersOnlineOK),
          onlineErr == nil,
          onlines == ["111222333"],
          offlines == ["444555666"] else {
        fail("peers_online success event decode mismatch")
    }
    let peersOnlineErr = "{\"type\":\"peers_online\",\"error\":\"No online query result\"}"
    guard case .peersOnline(let errOnlines, let errOfflines, let errText)? = MdBridgeEvent.decode(from: peersOnlineErr),
          errOnlines.isEmpty,
          errOfflines.isEmpty,
          errText == "No online query result" else {
        fail("peers_online error event decode mismatch")
    }
    guard MdBridgeEvent.decode(from: "{\"type\":\"peers_online\"}") == nil else {
        fail("malformed peers_online event unexpectedly decoded")
    }

    let okJSON = "{\"type\":\"account_devices\",\"devices\":[{\"id\":\"111222333\",\"alias\":\"\",\"hostname\":\"h\",\"username\":\"u\",\"platform\":\"Mac OS\"}]}"
    guard case .accountDevices(let devices, let error)? = MdBridgeEvent.decode(from: okJSON),
          error == nil,
          devices.count == 1,
          devices[0].platform == "Mac OS",
          devices[0].online == nil else {
        fail("account_devices success event decode mismatch")
    }
    let errJSON = "{\"type\":\"account_devices\",\"error\":\"not logged in\"}"
    guard case .accountDevices(let errDevices, let errMsg)? = MdBridgeEvent.decode(from: errJSON),
          errDevices.isEmpty,
          errMsg == "not logged in" else {
        fail("account_devices error event decode mismatch")
    }

    // Unknown event with unexpected types for fields used by known events must still decode as .unknown.
    let unknownJSON = "{\"type\":\"future_event\",\"online\":\"not-a-bool\",\"status_num\":\"bad\",\"error\":42,\"devices\":{\"nested\":true},\"onlines\":123}"
    guard case .unknown(let unknownType, let raw)? = MdBridgeEvent.decode(from: unknownJSON),
          unknownType == "future_event",
          raw == unknownJSON else {
        fail("unknown event with unexpected field types did not decode as .unknown")
    }
    print("event_decode: ok (peers_changed, online_state, peers_online, account_devices, unknown)")
}

do {
    let audioOpt = try bridge.option("enable-audio")
    print("option(enable-audio): \(formatOptionalValue(audioOpt))")
} catch {
    fail("option(\"enable-audio\") threw unexpected error: \(error)")
}

do {
    let langOpt = try bridge.localOption("lang")
    print("local_option(lang): \(formatOptionalValue(langOpt))")
} catch {
    fail("localOption(\"lang\") threw unexpected error: \(error)")
}

do {
    _ = try bridge.option("password")
    fail("option(\"password\") unexpectedly succeeded")
} catch MdBridgeError.bridge(let message) {
    print("secret_option(password): refused (\(message))")
} catch {
    fail("option(\"password\") threw unexpected error kind: \(error)")
}

// Verify write-error propagation without writing anything to the real config.
do {
    try bridge.setLocalOption("md-virtual-display", "Y")
    fail("setLocalOption(\"md-virtual-display\", \"Y\") unexpectedly succeeded")
} catch MdBridgeError.bridge(let message) {
    print("locked_local_option(md-virtual-display): refused (\(message))")
} catch {
    fail("setLocalOption(\"md-virtual-display\", \"Y\") threw unexpected error kind: \(error)")
}

// Verify peer write methods reject invalid inputs before touching any real config.
do {
    try bridge.setAlias("../bad", "Valid")
    fail("setAlias with invalid peer id unexpectedly succeeded")
} catch MdBridgeError.bridge(let message) {
    print("set_alias(invalid_id): refused (\(message))")
} catch {
    fail("setAlias(invalid_id) threw unexpected error kind: \(error)")
}

do {
    try bridge.setAlias("123456789", String(repeating: "a", count: 65))
    fail("setAlias with over-long alias unexpectedly succeeded")
} catch MdBridgeError.bridge(let message) {
    print("set_alias(overlong): refused (\(message))")
} catch {
    fail("setAlias(overlong) threw unexpected error kind: \(error)")
}

do {
    try bridge.setFavorite("bad id", true)
    fail("setFavorite with invalid peer id unexpectedly succeeded")
} catch MdBridgeError.bridge(let message) {
    print("set_favorite(invalid_id): refused (\(message))")
} catch {
    fail("setFavorite(invalid_id) threw unexpected error kind: \(error)")
}

do {
    try bridge.removePeer("../bad")
    fail("removePeer with invalid peer id unexpectedly succeeded")
} catch MdBridgeError.bridge(let message) {
    print("remove_peer(invalid_id): refused (\(message))")
} catch {
    fail("removePeer(invalid_id) threw unexpected error kind: \(error)")
}

print("bridge_smoke: PASS")
