import SwiftUI

// MARK: - Drag-to-send floating panel (controlled side)

/// UU 「被控时拖拽文件显示发送浮窗」: while this Mac is being controlled, a
/// file drag started anywhere brings up a panel on the right of the screen.
/// Files dropped on it go to a controller after a confirmation.
/// Runs in the connection-manager process; Flutter ("mydesk/drag_overlay")
/// supplies the eligible controllers and the strings, and sends the files.
final class MdDragOverlay: NSObject {
    static let shared = MdDragOverlay()

    struct Target { let conn: Int; let name: String }

    /// Held for the life of the process: the handler below only keeps a
    /// weak reference, and nothing else retains the channel object.
    private static var channel: FlutterMethodChannel?

    static func register(_ registrar: FlutterPluginRegistrar) {
        // Only the connection-manager process shows the panel.
        guard CommandLine.arguments.dropFirst().first == "--cm" else { return }
        let channel = FlutterMethodChannel(name: "mydesk/drag_overlay",
                                           binaryMessenger: registrar.messenger)
        Self.channel = channel
        channel.setMethodCallHandler { [weak channel] call, result in
            guard let channel = channel else { result(nil); return }
            switch call.method {
            case "configure":
                shared.configure(call.arguments as? [String: Any] ?? [:], owner: channel)
                result(true)
            default:
                result(FlutterMethodNotImplemented)
            }
        }
    }

    private weak var owner: FlutterMethodChannel?
    private var targets: [Target] = []
    private var strings: [String: String] = [:]
    private var monitor: Any?
    private var dragChangeCount = 0
    private var panel: MdDragOverlayPanel?
    private var releaseTimer: Timer?
    private var releasedTicks = 0

    private func configure(_ args: [String: Any], owner: FlutterMethodChannel) {
        self.owner = owner
        strings = args["strings"] as? [String: String] ?? strings
        targets = (args["targets"] as? [[String: Any]] ?? []).compactMap { t in
            guard let conn = (t["conn"] as? NSNumber)?.intValue else { return nil }
            return Target(conn: conn, name: t["name"] as? String ?? "")
        }
        let enabled = args["enabled"] as? Bool == true && !targets.isEmpty
        if enabled {
            startWatching()
            panel?.updateTargets(targets)
        } else {
            stopWatching()
            hide()
        }
    }

    func text(_ key: String) -> String { strings[key] ?? key }

    // MARK: Watching drags in other apps

    private func startWatching() {
        guard monitor == nil else { return }
        dragChangeCount = NSPasteboard(name: .drag).changeCount
        monitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] _ in
            self?.otherAppDragged()
        }
    }

    private func stopWatching() {
        if let monitor = monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// A new drag session writes the drag pasteboard: show the panel for
    /// file drags only.
    private func otherAppDragged() {
        let board = NSPasteboard(name: .drag)
        guard board.changeCount != dragChangeCount else { return }
        dragChangeCount = board.changeCount
        guard panel?.isVisible != true,
              board.canReadObject(forClasses: [NSURL.self],
                                  options: [.urlReadingFileURLsOnly: true])
        else { return }
        show()
    }

    // MARK: Panel

    private func show() {
        let panel = MdDragOverlayPanel(overlay: self)
        self.panel = panel
        panel.updateTargets(targets)
        panel.showIdle()
        watchRelease()
    }

    func hide() {
        releaseTimer?.invalidate()
        releaseTimer = nil
        let dismissed = panel
        panel = nil
        dismissed?.orderOut(nil)
    }

    /// Hide again once the drag ends anywhere but on the panel. The drop
    /// itself arrives just after the button is released, hence two ticks.
    private func watchRelease() {
        releaseTimer?.invalidate()
        releasedTicks = 0
        releaseTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] timer in
            guard let self = self, let panel = self.panel, panel.isVisible,
                  panel.state == .idle || panel.state == .ready
            else { timer.invalidate(); return }
            if NSEvent.pressedMouseButtons & 1 == 0 {
                self.releasedTicks += 1
                if self.releasedTicks >= 2 { self.hide() }
            } else {
                self.releasedTicks = 0
            }
        }
    }

    func send(conn: Int, paths: [String], done: @escaping (Bool) -> Void) {
        guard let owner = owner else { done(false); return }
        owner.invokeMethod("send", arguments: ["conn": conn, "paths": paths]) { reply in
            done(reply as? Bool == true)
        }
    }
}

final class MdDragOverlayPanel: NSPanel {
    enum State { case idle, ready, confirm, sending }

    private static let blue = NSColor(srgbRed: 0x5B / 255.0, green: 0x91 / 255.0, blue: 0xFD / 255.0, alpha: 1)
    private static let ink = NSColor(srgbRed: 0x1F / 255.0, green: 0x23 / 255.0, blue: 0x29 / 255.0, alpha: 1)
    private static let grey = NSColor(srgbRed: 0x86 / 255.0, green: 0x90 / 255.0, blue: 0x9C / 255.0, alpha: 1)
    private static let line = NSColor(srgbRed: 0xC9 / 255.0, green: 0xCD / 255.0, blue: 0xD4 / 255.0, alpha: 1)
    private static let idleSize = NSSize(width: 300, height: 214)
    private static let confirmSize = NSSize(width: 340, height: 206)

    private unowned let overlay: MdDragOverlay
    private(set) var state: State = .idle
    private var targets: [MdDragOverlay.Target] = []
    private var selectedConn: Int?
    private var paths: [String] = []
    private let card = MdDragOverlayCard()

    override var canBecomeKey: Bool {
        if #available(macOS 11, *) { return state == .confirm || state == .sending }
        return super.canBecomeKey
    }

    init(overlay: MdDragOverlay) {
        self.overlay = overlay
        super.init(contentRect: NSRect(origin: .zero, size: Self.idleSize),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .statusBar
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .aqua)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        card.panel = self
        contentView = card
    }

    func updateTargets(_ targets: [MdDragOverlay.Target]) {
        self.targets = targets
        guard state == .confirm || state == .sending else { return }
        guard targets.contains(where: { $0.conn == selectedConn }) else {
            overlay.hide()
            return
        }
        if #available(macOS 11, *) {
            place()
            rebuildSwiftUI()
        } else if state == .confirm {
            rebuild()
        }
    }

    func showIdle() {
        paths = []
        setState(.idle)
        place()
        orderFrontRegardless()
    }

    private func place() {
        let confirming = state == .confirm || state == .sending
        let mouse = NSEvent.mouseLocation
        let mouseScreen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        if #available(macOS 11, *) {
            guard let visible = (confirming ? screen ?? mouseScreen : mouseScreen)?.visibleFrame else { return }
            let size = confirming ? MdSwiftDragConfirm.size(hasPicker: targets.count > 1) : MdSwiftDragDrop.size
            let x = confirming ? visible.midX - size.width / 2 : visible.maxX - size.width - 50
            let y = confirming ? visible.midY - size.height / 2 : visible.minY + (visible.height - size.height) * 0.6
            setFrame(NSRect(x: max(visible.minX, x), y: max(visible.minY, y),
                            width: size.width, height: size.height), display: true)
            return
        }
        let size = confirming ? Self.confirmSize : Self.idleSize
        guard let visible = mouseScreen?.visibleFrame else { return }
        setFrame(NSRect(x: visible.maxX - size.width - 16, y: visible.maxY - size.height - 16,
                        width: size.width, height: size.height), display: true)
    }

    private func setState(_ state: State) {
        let resize = (self.state == .confirm || self.state == .sending) != (state == .confirm || state == .sending)
        self.state = state
        if resize && isVisible { place() }
        rebuild()
    }

    // MARK: Drops

    func dragEntered(_ info: NSDraggingInfo) -> NSDragOperation {
        guard state == .idle || state == .ready, !fileURLs(info).isEmpty else { return [] }
        setState(.ready)
        return .copy
    }

    func dragExited() {
        if state == .ready { setState(.idle) }
    }

    func dropped(_ info: NSDraggingInfo) -> Bool {
        let urls = fileURLs(info)
        guard state == .idle || state == .ready, !urls.isEmpty, let target = targets.first else { return false }
        paths = urls.map(\.path)
        selectedConn = target.conn
        card.failed = false
        setState(.confirm)
        return true
    }

    private func fileURLs(_ info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                             options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    // MARK: Content

    private func rebuild() {
        if #available(macOS 11, *) {
            rebuildSwiftUI()
            return
        }
        card.drop = state == .idle || state == .ready
        card.highlighted = state == .ready
        card.subviews.forEach { $0.removeFromSuperview() }
        switch state {
        case .idle, .ready: buildDrop()
        case .confirm, .sending: buildConfirm()
        }
        card.needsDisplay = true
    }

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                       color: NSColor = MdDragOverlayPanel.ink) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byTruncatingMiddle
        field.translatesAutoresizingMaskIntoConstraints = false
        return field
    }

    private func closeButton() -> NSButton {
        let button = NSButton(title: "", target: self, action: #selector(closeTapped))
        button.isBordered = false
        if #available(macOS 11, *) {
            button.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
            button.contentTintColor = Self.grey
        } else {
            button.attributedTitle = NSAttributedString(string: "✕", attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: Self.grey])
        }
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }

    private func buildDrop() {
        let logo = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        logo.translatesAutoresizingMaskIntoConstraints = false
        let title = label(overlay.text("app"), size: 13, weight: .medium)
        let close = closeButton()
        let icon = MdDragOverlayIcon(filled: state == .ready, tint: state == .ready ? Self.blue : Self.grey)
        icon.translatesAutoresizingMaskIntoConstraints = false
        let main = label(overlay.text(state == .ready ? "ready" : "compact"), size: 13,
                         weight: .medium, color: state == .ready ? Self.blue : Self.ink)
        main.alignment = .center
        let hint = label(overlay.text("hint"), size: 11, color: Self.grey)
        hint.alignment = .center
        [logo, title, close, icon, main, hint].forEach(card.addSubview)
        NSLayoutConstraint.activate([
            logo.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            logo.topAnchor.constraint(equalTo: card.topAnchor, constant: 13),
            logo.widthAnchor.constraint(equalToConstant: 18),
            logo.heightAnchor.constraint(equalToConstant: 18),
            title.leadingAnchor.constraint(equalTo: logo.trailingAnchor, constant: 6),
            title.centerYAnchor.constraint(equalTo: logo.centerYAnchor),
            close.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            close.centerYAnchor.constraint(equalTo: logo.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 20),
            close.heightAnchor.constraint(equalToConstant: 20),
            icon.centerXAnchor.constraint(equalTo: card.centerXAnchor),
            icon.topAnchor.constraint(equalTo: card.topAnchor, constant: 66),
            icon.widthAnchor.constraint(equalToConstant: 48),
            icon.heightAnchor.constraint(equalToConstant: 48),
            main.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 12),
            main.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 24),
            main.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -24),
            hint.topAnchor.constraint(equalTo: main.bottomAnchor, constant: 6),
            hint.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 24),
            hint.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -24),
        ])
    }

    private func summary() -> String {
        let names = paths.map { ($0 as NSString).lastPathComponent }
        guard let first = names.first else { return overlay.text("file") }
        if names.count == 1 { return first }
        return overlay.text("summary")
            .replacingOccurrences(of: "{0}", with: first)
            .replacingOccurrences(of: "{1}", with: "\(names.count)")
    }

    private func buildConfirm() {
        guard let selected = targets.firstIndex(where: { $0.conn == selectedConn }) else { return }
        let title = label(overlay.text("sendTo"), size: 14, weight: .semibold)
        let close = closeButton()
        let fileIcon = NSImageView(image: NSWorkspace.shared.icon(forFile: paths.first ?? "/"))
        fileIcon.translatesAutoresizingMaskIntoConstraints = false
        let name = label(summary(), size: 13, weight: .medium)
        let destination: NSView
        if targets.count > 1 {
            let popUp = NSPopUpButton(frame: .zero, pullsDown: false)
            popUp.controlSize = .small
            popUp.font = .systemFont(ofSize: 12)
            for target in targets {
                let title = overlay.text("destination").replacingOccurrences(of: "{0}", with: target.name)
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.tag = target.conn
                popUp.menu?.addItem(item)
            }
            popUp.selectItem(at: selected)
            popUp.target = self
            popUp.action = #selector(targetChosen(_:))
            popUp.translatesAutoresizingMaskIntoConstraints = false
            destination = popUp
        } else {
            destination = label(overlay.text("destination")
                .replacingOccurrences(of: "{0}", with: targets.first?.name ?? ""), size: 12, color: Self.grey)
        }
        let path = label(overlay.text("path"), size: 12, color: Self.grey)
        let failed = label(state == .sending ? "" : (card.failed ? overlay.text("failed") : ""),
                           size: 12, color: .systemRed)
        let cancel = MdDragOverlayButton(title: overlay.text("cancel"), primary: false,
                                         target: self, action: #selector(closeTapped))
        let send = MdDragOverlayButton(title: overlay.text(state == .sending ? "sending" : "send"),
                                       primary: true, target: self, action: #selector(sendTapped))
        send.isEnabled = state == .confirm
        [title, close, fileIcon, name, destination, path, failed, cancel, send].forEach(card.addSubview)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            title.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            close.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            close.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 20),
            close.heightAnchor.constraint(equalToConstant: 20),
            fileIcon.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            fileIcon.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 16),
            fileIcon.widthAnchor.constraint(equalToConstant: 36),
            fileIcon.heightAnchor.constraint(equalToConstant: 36),
            name.leadingAnchor.constraint(equalTo: fileIcon.trailingAnchor, constant: 10),
            name.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -20),
            name.centerYAnchor.constraint(equalTo: fileIcon.centerYAnchor),
            destination.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            destination.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -20),
            destination.topAnchor.constraint(equalTo: fileIcon.bottomAnchor, constant: 14),
            path.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            path.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -20),
            path.topAnchor.constraint(equalTo: destination.bottomAnchor, constant: 6),
            send.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),
            send.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
            send.widthAnchor.constraint(greaterThanOrEqualToConstant: 72),
            send.heightAnchor.constraint(equalToConstant: 28),
            cancel.trailingAnchor.constraint(equalTo: send.leadingAnchor, constant: -10),
            cancel.bottomAnchor.constraint(equalTo: send.bottomAnchor),
            cancel.widthAnchor.constraint(greaterThanOrEqualToConstant: 72),
            cancel.heightAnchor.constraint(equalToConstant: 28),
            failed.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            failed.centerYAnchor.constraint(equalTo: send.centerYAnchor),
            failed.trailingAnchor.constraint(lessThanOrEqualTo: cancel.leadingAnchor, constant: -8),
        ])
    }

    @objc private func targetChosen(_ sender: NSPopUpButton) {
        if let conn = sender.selectedItem?.tag { chooseTarget(conn) }
    }

    private func chooseTarget(_ conn: Int) {
        guard state == .confirm, conn != selectedConn, targets.contains(where: { $0.conn == conn }) else { return }
        selectedConn = conn
        if #available(macOS 11, *) { rebuildSwiftUI() }
    }

    @objc private func closeTapped() {
        guard isVisible else { return }
        card.failed = false
        overlay.hide()
    }

    @objc private func sendTapped() {
        guard isVisible, state == .confirm, let conn = selectedConn,
              targets.contains(where: { $0.conn == conn }) else { return }
        card.failed = false
        setState(.sending)
        overlay.send(conn: conn, paths: paths) { [weak self] ok in
            guard let self = self, self.isVisible, self.state == .sending else { return }
            if ok {
                self.overlay.hide()
            } else {
                self.card.failed = true
                self.setState(.confirm)
            }
        }
    }

    @available(macOS 11, *)
    private func rebuildSwiftUI() {
        switch state {
        case .idle, .ready:
            present(MdSwiftDragDrop(prompt: overlay.text("compact"), hint: overlay.text("hint"),
                                    ready: state == .ready))
        case .confirm, .sending:
            guard let conn = selectedConn,
                  let recipient = targets.first(where: { $0.conn == conn }) else { return }
            let selection = Binding(get: { [weak self] in self?.selectedConn ?? conn },
                                    set: { [weak self] in self?.chooseTarget($0) })
            let destination = overlay.text("destination")
            let title = targets.count == 1
                ? destination.replacingOccurrences(of: "{0}", with: recipient.name)
                : overlay.text("sendTo")
            present(MdSwiftDragConfirm(
                title: title, summary: summary(), path: overlay.text("path"),
                targets: targets, destination: destination, selection: selection,
                error: card.failed ? overlay.text("failed") : nil,
                sending: state == .sending, cancelLabel: overlay.text("cancel"),
                sendLabel: overlay.text(state == .sending ? "sending" : "send"),
                cancel: { [weak self] in self?.closeTapped() },
                send: { [weak self] in self?.sendTapped() }
            ), interactive: true)
        }
    }

    @available(macOS 11, *)
    private func present<Content: View>(_ view: Content, interactive: Bool = false) {
        if let host = card.subviews.first as? MdSwiftDragHost<Content> {
            host.rootView = view
            return
        }
        card.subviews.forEach { $0.removeFromSuperview() }
        let host = MdSwiftDragHost(rootView: view)
        host.interactive = interactive
        host.frame = card.bounds
        host.autoresizingMask = [.width, .height]
        card.addSubview(host)
    }
}

@available(macOS 11, *)
private final class MdSwiftDragHost<Content: View>: NSHostingView<Content> {
    var interactive = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        interactive ? super.hitTest(point) : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { interactive }
    override var needsPanelToBecomeKey: Bool { interactive }
}

@available(macOS 11, *)
private struct MdSwiftDragDrop: View {
    static let size = NSSize(width: 300, height: 330)

    let prompt: String
    let hint: String
    let ready: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18)
        let green = Color(MdPalette.rgb(0x16825D))
        VStack(spacing: 10) {
            Image(systemName: "arrow.up")
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(green)
                .frame(width: 52, height: 52)
                .background(Circle().fill(Color(MdPalette.rgb(ready ? 0xC8E9D9 : 0xDDF0E7))))
                .accessibilityHidden(true)
            Text(verbatim: prompt)
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(Color(MdPalette.rgb(0x1C2320)))
                .frame(maxWidth: 220)
            Text(verbatim: hint)
                .font(.system(size: 12))
                .foregroundColor(Color(MdPalette.rgb(0x8A938D)))
        }
        .multilineTextAlignment(.center)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(shape.fill(Color.white.opacity(ready ? 1 : 0.96)))
        .overlay(shape.strokeBorder(green, style: StrokeStyle(lineWidth: 2, dash: [5, 5])))
    }
}

@available(macOS 11, *)
private struct MdSwiftDragConfirm: View {
    static func size(hasPicker: Bool) -> NSSize {
        NSSize(width: 380, height: hasPicker ? 224 : 188)
    }

    let title: String
    let summary: String
    let path: String
    let targets: [MdDragOverlay.Target]
    let destination: String
    @Binding var selection: Int
    let error: String?
    let sending: Bool
    let cancelLabel: String
    let sendLabel: String
    let cancel: () -> Void
    let send: () -> Void

    private let ink = Color(MdPalette.rgb(0x1C2320))
    private let green = Color(MdPalette.rgb(0x16825D))

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            let heading = Text(verbatim: title)
                .font(.system(size: 18, weight: .bold))
                .frame(height: 22)
                .accessibilityAddTraits(.isHeader)
            if targets.count == 1 {
                heading
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(Text(verbatim: title))
            } else {
                heading
            }
            HStack(spacing: 10) {
                Image(systemName: "doc")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundColor(Color(MdPalette.rgb(0x5C6660)))
                    .frame(width: 22)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: summary)
                        .font(.system(size: 13, weight: .bold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: path)
                        .font(.system(size: 12))
                        .foregroundColor(Color(MdPalette.rgb(0x8A938D)))
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .frame(height: 56)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(MdPalette.rgb(0xF3F4F1))))
            if targets.count > 1 {
                Picker(selection: $selection, label: Text(verbatim: title)) {
                    ForEach(targets, id: \.conn) { target in
                        Text(verbatim: destination.replacingOccurrences(of: "{0}", with: target.name))
                            .tag(target.conn)
                    }
                }
                .labelsHidden()
                .frame(height: 22)
                .disabled(sending)
            }
            HStack(spacing: 8) {
                if let error = error {
                    Text(verbatim: error)
                        .font(.system(size: 12))
                        .foregroundColor(.red)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                button(cancelLabel, fill: Color(MdPalette.rgb(0xE6E8E3)), text: ink, action: cancel)
                    .keyboardShortcut(.cancelAction)
                button(sendLabel, fill: green, text: .white, action: send)
                    .disabled(sending)
                    .opacity(sending ? 0.55 : 1)
            }
        }
        .foregroundColor(ink)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 18).fill(Color.white))
    }

    private func button(_ label: String, fill: Color, text: Color,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: label)
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(text)
                .padding(.horizontal, 18)
                .frame(minWidth: 62)
                .frame(height: 34)
                .background(Capsule().fill(fill))
                .contentShape(Capsule())
        }
        .buttonStyle(PlainButtonStyle())
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// AppKit drop destination and the card drawing for older macOS versions.
final class MdDragOverlayCard: NSView {
    weak var panel: MdDragOverlayPanel?
    var drop = true
    var highlighted = false
    var failed = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        if #available(macOS 11, *) { return }
        let body = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        NSColor.white.setFill()
        body.fill()
        NSColor(white: 0, alpha: 0.08).setStroke()
        body.lineWidth = 1
        body.stroke()
        guard drop else { return }
        let zone = NSRect(x: 12, y: 44, width: bounds.width - 24, height: bounds.height - 56)
        let path = NSBezierPath(roundedRect: zone, xRadius: 8, yRadius: 8)
        let blue = NSColor(srgbRed: 0x5B / 255.0, green: 0x91 / 255.0, blue: 0xFD / 255.0, alpha: 1)
        if highlighted {
            blue.withAlphaComponent(0.08).setFill()
            path.fill()
        }
        (highlighted ? blue : NSColor(srgbRed: 0xC9 / 255.0, green: 0xCD / 255.0, blue: 0xD4 / 255.0, alpha: 1)).setStroke()
        path.lineWidth = 1
        path.setLineDash([4, 3], count: 2, phase: 0)
        path.stroke()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        panel?.dragEntered(sender) ?? []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        panel?.state == .ready ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        panel?.dragExited()
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        panel?.dropped(sender) ?? false
    }
}

/// A screen with an arrow leaving it: outlined while waiting, filled once
/// files hover over the panel.
final class MdDragOverlayIcon: NSView {
    private let filled: Bool
    private let tint: NSColor

    init(filled: Bool, tint: NSColor) {
        self.filled = filled
        self.tint = tint
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let s = min(bounds.width, bounds.height) / 48
        func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
            NSRect(x: x * s, y: y * s, width: w * s, height: h * s)
        }
        tint.setStroke()
        tint.setFill()
        let screen = NSBezierPath(roundedRect: rect(6, 16, 36, 24), xRadius: 4 * s, yRadius: 4 * s)
        screen.lineWidth = 2.5 * s
        if filled {
            tint.withAlphaComponent(0.18).setFill()
            screen.fill()
            tint.setFill()
        }
        screen.stroke()
        let stand = NSBezierPath()
        stand.move(to: NSPoint(x: 17 * s, y: 44.5 * s))
        stand.line(to: NSPoint(x: 31 * s, y: 44.5 * s))
        stand.lineWidth = 2.5 * s
        stand.lineCapStyle = .round
        stand.stroke()
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: 24 * s, y: 30 * s))
        arrow.line(to: NSPoint(x: 24 * s, y: 5 * s))
        arrow.move(to: NSPoint(x: 17 * s, y: 12 * s))
        arrow.line(to: NSPoint(x: 24 * s, y: 5 * s))
        arrow.line(to: NSPoint(x: 31 * s, y: 12 * s))
        arrow.lineWidth = 2.5 * s
        arrow.lineCapStyle = .round
        arrow.lineJoinStyle = .round
        arrow.stroke()
    }
}

/// Rounded push button that works in a non-key panel: blue when primary.
final class MdDragOverlayButton: NSControl {
    private let title: String
    private let primary: Bool
    private var pressed = false

    init(title: String, primary: Bool, target: AnyObject, action: Selector) {
        self.title = title
        self.primary = primary
        super.init(frame: .zero)
        self.target = target
        self.action = action
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isEnabled: Bool { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var intrinsicContentSize: NSSize {
        let width = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)]).width
        return NSSize(width: ceil(width) + 32, height: 28)
    }

    override func draw(_ dirtyRect: NSRect) {
        let blue = NSColor(srgbRed: 0x5B / 255.0, green: 0x91 / 255.0, blue: 0xFD / 255.0, alpha: 1)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        var fill = primary ? blue : NSColor.white
        if !isEnabled { fill = fill.withAlphaComponent(primary ? 0.55 : 1) }
        if pressed { fill = fill.blended(withFraction: 0.12, of: .black) ?? fill }
        fill.setFill()
        path.fill()
        if !primary {
            NSColor(srgbRed: 0xC9 / 255.0, green: 0xCD / 255.0, blue: 0xD4 / 255.0, alpha: 1).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: primary ? NSColor.white
                : NSColor(srgbRed: 0x1F / 255.0, green: 0x23 / 255.0, blue: 0x29 / 255.0, alpha: 1),
        ]
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2,
                                             y: (bounds.height - size.height) / 2), withAttributes: attrs)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressed = true
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard pressed else { return }
        pressed = false
        needsDisplay = true
        if bounds.contains(convert(event.locationInWindow, from: nil)), let action = action {
            NSApp.sendAction(action, to: target, from: self)
        }
    }
}

// MARK: - File drops on session windows

/// desktop_drop's macOS plugin always attaches its drop view to the main
/// window, whichever engine registers it, so files dropped on a remote
/// screen (remote_drop.dart) never arrived. Same "desktop_drop" channel
/// protocol, attached to the registering window's own Flutter view.
final class MdSessionDropTarget: NSView {
    static func register(_ controller: FlutterViewController) {
        let registrar = controller.registrar(forPlugin: "DesktopDropPlugin")
        let channel = FlutterMethodChannel(name: "desktop_drop",
                                           binaryMessenger: registrar.messenger)
        let target = MdSessionDropTarget(frame: controller.view.bounds, channel: channel)
        target.autoresizingMask = [.width, .height]
        controller.view.addSubview(target)
    }

    private let channel: FlutterMethodChannel

    private init(frame: NSRect, channel: FlutterMethodChannel) {
        self.channel = channel
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { return nil }

    // Like desktop_drop's own target: mouse events it gets go up the
    // responder chain to the Flutter view underneath.

    private func point(_ info: NSDraggingInfo) -> [CGFloat] {
        let p = convert(info.draggingLocation, from: nil)
        return [p.x, isFlipped ? p.y : bounds.height - p.y]
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        channel.invokeMethod("entered", arguments: point(sender))
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        channel.invokeMethod("updated", arguments: point(sender))
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        channel.invokeMethod("exited", arguments: nil)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        channel.invokeMethod("performOperation", arguments: urls.map(\.path))
        return true
    }
}
