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
guard abiVersion >= 1 else {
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
    let peers = try bridge.peers()
    print("peers: recent=\(peers.recent.count) favorites=\(peers.favorites.count)")
} catch {
    fail("peers() threw unexpected error: \(error)")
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

print("bridge_smoke: PASS")
