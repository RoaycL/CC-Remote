import Cocoa
import SwiftUI

@available(macOS 11, *)
final class MdRemotePasswordPrompt: NSPanel {
    private static var prompts: [ObjectIdentifier: MdRemotePasswordPrompt] = [:]

    private let alertID: String
    private let sourceID: ObjectIdentifier
    private weak var source: NSWindow?
    private var completion: (([String: Any]) -> Void)?

    override var canBecomeKey: Bool { true }

    static func show(_ args: [String: Any], from source: NSWindow, over main: NSWindow?,
                     done: @escaping ([String: Any]) -> Void) -> Bool {
        guard let id = args["id"] as? String,
              let buttons = args["buttons"] as? [String], buttons.count == 2,
              prompts[ObjectIdentifier(source)] == nil,
              let parent = [main, source].compactMap({ $0 }).first(where: { window in
                  window.isVisible && !window.isMiniaturized && window.attachedSheet == nil &&
                      !prompts.values.contains(where: { $0.parent === window })
              }) else { return false }

        let panel = MdRemotePasswordPrompt(id: id, source: source, frame: parent.frame, done: done)
        let input = args["input"] as? [String: Any]
        panel.title = args["title"] as? String ?? ""
        panel.contentView = NSHostingView(rootView: MdRemotePasswordCard(
            title: panel.title, message: args["message"] as? String ?? "",
            placeholder: input?["placeholder"] as? String,
            showPassword: input?["showPassword"] as? String ?? "Show password",
            hidePassword: input?["hidePassword"] as? String ?? "Hide password",
            rememberLabel: args["checkbox"] as? String, remember: args["checked"] as? Bool ?? false,
            submitLabel: buttons[0], cancelLabel: buttons[1],
            cornerRadius: parent.styleMask.contains(.fullScreen) ? 0 : 12
        ) { [weak panel] button, text, remember in
            panel?.finish(button: button, text: text, remember: remember)
        })
        prompts[panel.sourceID] = panel
        let notifications = NotificationCenter.default
        notifications.addObserver(panel, selector: #selector(parentResized),
                                  name: NSWindow.didResizeNotification, object: parent)
        notifications.addObserver(panel, selector: #selector(windowClosing),
                                  name: NSWindow.willCloseNotification, object: source)
        if parent !== source {
            notifications.addObserver(panel, selector: #selector(windowClosing),
                                      name: NSWindow.willCloseNotification, object: parent)
            parent.orderFront(nil)
        }
        parent.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        return true
    }

    static func dismiss(in source: NSWindow, ids: [String]?) {
        guard let panel = prompts[ObjectIdentifier(source)],
              ids?.contains(panel.alertID) ?? true else { return }
        panel.finish(button: -1)
    }

    private init(id: String, source: NSWindow, frame: NSRect, done: @escaping ([String: Any]) -> Void) {
        alertID = id
        sourceID = ObjectIdentifier(source)
        self.source = source
        completion = done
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

    @objc private func windowClosing(_ notification: Notification) {
        finish(button: notification.object as? NSWindow === source ? -1 : 1)
    }

    private func finish(button: Int, text: String = "", remember: Bool = false) {
        guard let done = completion else { return }
        completion = nil
        Self.prompts[sourceID] = nil
        NotificationCenter.default.removeObserver(self)
        parent?.removeChildWindow(self)
        orderOut(nil)
        contentView = nil
        if button == 0, !text.isEmpty { source?.makeKeyAndOrderFront(nil) }
        done(["button": button, "text": text, "checked": remember])
    }
}

@available(macOS 11, *)
private struct MdRemotePasswordCard: View {
    let title: String
    let message: String
    let placeholder: String?
    let showPassword: String
    let hidePassword: String
    let rememberLabel: String?
    @State var remember: Bool
    let submitLabel: String
    let cancelLabel: String
    let cornerRadius: CGFloat
    let reply: (Int, String, Bool) -> Void

    @State private var password = ""
    @State private var revealed = false

    private let surface = Color(MdPalette.color(0xFFFFFF, 0x1D2220))
    private let ink = MdPalette.color(0x1C2320, 0xE9EDEA)
    private let secondary = Color(MdPalette.color(0x5C6660, 0xA7B0AB))
    private let border = Color(MdPalette.color(0xDADDD7, 0x343B37))
    private let cancelFill = Color(MdPalette.color(0xF3F4F1, 0x141816))
    private let accent = Color(MdPalette.color(0x16825D, 0x2FA678))

    private var canSubmit: Bool { placeholder == nil || !trimmedPassword.isEmpty }

    private var trimmedPassword: String {
        password.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(Color(MdPalette.color(0x1C2320, 0x000000, alpha: 0.35)))
            VStack(alignment: .leading, spacing: 14) {
                Text(verbatim: title)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(Color(ink))
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: message)
                    .font(.system(size: 14))
                    .foregroundColor(secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: placeholder == nil ? nil : 38, alignment: .topLeading)
                if let placeholder = placeholder { field(placeholder) }
                HStack(spacing: 10) {
                    if let label = rememberLabel {
                        Toggle(isOn: $remember) { Text(verbatim: label).font(.system(size: 13)) }
                            .toggleStyle(CheckboxToggleStyle())
                    }
                    Spacer(minLength: 0)
                    button(cancelLabel, fill: cancelFill, foreground: Color(ink), padding: 18, action: cancel)
                        .keyboardShortcut(.cancelAction)
                    button(submitLabel, fill: accent, foreground: .white, padding: 22, primary: true, action: submit)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSubmit)
                        .opacity(canSubmit ? 1 : 0.5)
                }
            }
            .padding(24)
            .frame(maxWidth: 380)
            .background(RoundedRectangle(cornerRadius: 20).fill(surface))
            .shadow(color: .black.opacity(0.25), radius: 30, y: 20)
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func field(_ placeholder: String) -> some View {
        let visibilityLabel = revealed ? hidePassword : showPassword
        return HStack(spacing: 8) {
            MdRemotePasswordField(text: $password, placeholder: placeholder, secure: !revealed,
                                  submit: submit, cancel: cancel, textColor: ink)
                .id(revealed)
                .frame(height: 28)
            Button { revealed.toggle() } label: {
                Image(systemName: revealed ? "eye.slash" : "eye")
                    .foregroundColor(secondary)
                    .frame(width: 22, height: 28)
            }
            .buttonStyle(PlainButtonStyle())
            .accessibilityLabel(Text(verbatim: visibilityLabel))
            .help(Text(verbatim: visibilityLabel))
        }
        .padding(.horizontal, 15)
        .frame(height: 50)
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(border))
    }

    private func button(_ label: String, fill: Color, foreground: Color, padding: CGFloat,
                        primary: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: label)
                .font(.system(size: 14, weight: primary ? .bold : .regular))
                .foregroundColor(foreground)
                .padding(.horizontal, padding)
                .frame(height: 40)
                .background(Capsule().fill(fill))
        }
        .buttonStyle(PlainButtonStyle())
        .fixedSize()
    }

    private func submit() {
        guard canSubmit else { return }
        let value = trimmedPassword
        password = ""
        reply(0, value, remember)
    }

    private func cancel() {
        password = ""
        reply(1, "", false)
    }
}

@available(macOS 11, *)
struct MdRemotePasswordField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let secure: Bool
    let submit: () -> Void
    var cancel: (() -> Void)? = nil
    var canFocus: (() -> Bool)? = nil
    var textColor = MdPalette.color(0x1C2320, 0xFFFFFF)

    func makeNSView(context: Context) -> NSTextField {
        let field = secure ? NSSecureTextField(frame: .zero) : NSTextField(frame: .zero)
        field.isBezeled = false
        field.drawsBackground = false
        field.font = .systemFont(ofSize: 20)
        field.textColor = textColor
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        if canFocus?() == false {
            field.isEnabled = false
            return field
        }
        DispatchQueue.main.async { [weak field, canFocus] in
            guard let field = field, canFocus?() != false else { return }
            field.window?.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.field = self
        if field.currentEditor() == nil, field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(field: self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var field: MdRemotePasswordField

        init(field: MdRemotePasswordField) { self.field = field }

        func controlTextDidChange(_ notification: Notification) {
            guard let input = notification.object as? NSTextField else { return }
            field.text = input.currentEditor()?.string ?? input.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.insertNewline(_:)):
                field.text = textView.string
                field.submit()
            case #selector(NSResponder.cancelOperation(_:)):
                if let cancel = field.cancel {
                    cancel()
                } else {
                    textView.string = ""
                    field.text = ""
                }
            default:
                return false
            }
            return true
        }
    }
}
