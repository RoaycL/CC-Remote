import SwiftUI

@available(macOS 11, *)
private final class MdSwiftRestartPanel: NSPanel {
    private var reply: ((Int) -> Void)?

    override var canBecomeKey: Bool { true }

    static func show(_ args: [String: Any], over window: NSWindow,
                     reply: @escaping (Int) -> Void) -> MdSwiftRestartPanel? {
        guard window.isVisible, !window.isMiniaturized, window.attachedSheet == nil,
              window.childWindows?.contains(where: \.isVisible) != true,
              NSApp.modalWindow == nil,
              let title = args["title"] as? String, let message = args["message"] as? String,
              let buttons = args["buttons"] as? [String], buttons.count == 2,
              args["destructive"] as? Int == 0, args["cancel"] as? Int == 1 else { return nil }

        let panel = MdSwiftRestartPanel(frame: window.frame, reply: reply)
        panel.title = title
        panel.contentView = NSHostingView(rootView: MdSwiftRestartCard(
            title: title, message: message, cancel: buttons[1], confirm: buttons[0],
            cornerRadius: window.styleMask.contains(.fullScreen) ? 0 : 12
        ) { [weak panel] index in panel?.finish(button: index) })
        NotificationCenter.default.addObserver(panel, selector: #selector(parentResized),
                                               name: NSWindow.didResizeNotification, object: window)
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        return panel
    }

    private init(frame: NSRect, reply: @escaping (Int) -> Void) {
        self.reply = reply
        super.init(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isExcludedFromWindowsMenu = true
        collectionBehavior.insert(.fullScreenAuxiliary)
    }

    @objc private func parentResized(_ notification: Notification) {
        if let parent = parent { setFrame(parent.frame, display: true) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.charactersIgnoringModifiers == "w",
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            finish(button: -1)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    func finish(button: Int, restoreFocus: Bool = true) {
        guard let reply = reply else { return }
        self.reply = nil
        let owner = parent
        let wasKey = isKeyWindow
        NotificationCenter.default.removeObserver(self)
        owner?.removeChildWindow(self)
        orderOut(nil)
        contentView = nil
        if restoreFocus && wasKey { owner?.makeKey() }
        reply(button)
    }
}

@available(macOS 11, *)
private struct MdSwiftRestartCard: View {
    let title: String
    let message: String
    let cancel: String
    let confirm: String
    let cornerRadius: CGFloat
    let reply: (Int) -> Void

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(Color(MdPalette.rgb(0x1C2320, 0.32))).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 14) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundColor(Color(MdPalette.color(0xC2412D, 0xFFA48D)))
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Color(MdPalette.color(0xFBE4DF, 0x582F2A))))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: title).font(.system(size: 18, weight: .bold))
                        .foregroundColor(Color(MdDeviceGridStyle.ink)).accessibilityAddTraits(.isHeader)
                    Text(verbatim: message).font(.system(size: 13))
                        .foregroundColor(Color(MdDeviceGridStyle.muted))
                        .lineSpacing(3)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 68, alignment: .topLeading)
                HStack(spacing: 8) {
                    Spacer()
                    Button(cancel) { reply(1) }
                        .buttonStyle(MdRemoteDialogButtonStyle()).keyboardShortcut(.cancelAction)
                    Button(confirm) { reply(0) }
                        .buttonStyle(MdRemoteDialogButtonStyle(role: .danger)).keyboardShortcut(.defaultAction)
                }
            }
            .padding(24)
            .frame(maxWidth: 400)
            .background(RoundedRectangle(cornerRadius: 18).fill(Color(MdDeviceGridStyle.surface)))
            .shadow(color: .black.opacity(0.20), radius: 26, y: 12)
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
    }
}

@available(macOS 11, *)
private struct MdRemoteDialogButtonStyle: ButtonStyle {
    enum Role { case neutral, primary, danger, dangerQuiet }

    @Environment(\.isEnabled) private var enabled
    var role: Role = .neutral
    var fullWidth = false

    private var colors: (NSColor, NSColor) {
        switch role {
        case .neutral: return (MdDeviceGridStyle.track, MdDeviceGridStyle.ink)
        case .primary: return (MdPalette.rgb(0x16825D), .white)
        case .danger: return (MdPalette.rgb(0xC2412D), .white)
        case .dangerQuiet: return (MdPalette.color(0xFBE4DF, 0x582F2A), MdPalette.color(0xC2412D, 0xFFA48D))
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(Color(colors.1))
            .padding(.horizontal, 18)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .frame(height: 34)
            .background(Capsule().fill(Color(colors.0)))
            .contentShape(Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.5)
    }
}
