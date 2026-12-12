import Cocoa
import SwiftUI

@available(macOS 11, *)
final class MdSwiftAuthSheet: NSPanel {
    private weak var channel: FlutterMethodChannel?
    private let token: String
    private var model: MdAuthSheetModel?

    override var canBecomeKey: Bool { true }

    static func active(in window: NSWindow) -> MdSwiftAuthSheet? {
        window.childWindows?.compactMap { $0 as? MdSwiftAuthSheet }.first
    }

    static func show(_ state: [String: Any], channel: FlutterMethodChannel, over parent: NSWindow) -> Bool {
        guard let token = state["sheet"] as? String, let form = MdAuthForm(state),
              parent.isVisible, !parent.isMiniaturized, parent.attachedSheet == nil,
              NSApp.modalWindow == nil else { return false }

        let panel = MdSwiftAuthSheet(token: token, channel: channel, frame: parent.frame)
        let model = MdAuthSheetModel(form: form) { [weak panel] id, value in
            panel?.send(id, value)
        }
        panel.model = model
        panel.title = form.title
        let host = NSHostingView(rootView: MdAuthOverlay(model: model,
            cornerRadius: parent.styleMask.contains(.fullScreen) ? 0 : 12))
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
        NotificationCenter.default.addObserver(panel, selector: #selector(parentResized),
                                               name: NSWindow.didResizeNotification, object: parent)
        parent.orderFront(nil)
        parent.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        return true
    }

    func matches(_ token: Any?, channel: FlutterMethodChannel) -> Bool {
        self.channel === channel && (token as? String) == self.token
    }

    func update(_ state: [String: Any]) {
        guard let form = MdAuthForm(state) else { return }
        title = form.title
        model?.update(form)
    }

    func finish(notify: Bool, restoreFocus: Bool = true) {
        let owner = parent
        let wasKey = isKeyWindow
        if let alert = attachedSheet { endSheet(alert, returnCode: .abort) }
        NotificationCenter.default.removeObserver(self)
        owner?.removeChildWindow(self)
        orderOut(nil)
        contentView = nil
        model = nil
        if restoreFocus && wasKey { owner?.makeKey() }
        if notify { send("_closed") }
        channel = nil
    }

    private init(token: String, channel: FlutterMethodChannel, frame: NSRect) {
        self.token = token
        self.channel = channel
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

    private func send(_ id: String, _ value: Any? = nil) {
        var args: [String: Any] = ["sheet": token, "id": id]
        if let value = value { args["value"] = value }
        channel?.invokeMethod("sheetEvent", arguments: args)
    }
}

private struct MdAuthForm {
    enum Kind: String {
        case login, register, verification

        var submit: String {
            switch self {
            case .login: return "login"
            case .register: return "register"
            case .verification: return "verify"
            }
        }

        var cancel: String { self == .verification ? "back" : "cancel" }
    }

    struct Field: Identifiable {
        let id: String
        let label: String
        let placeholder: String
        let value: String
        let revision: String
        let secure: Bool
        let maxLength: Int

        init?(_ row: [String: Any], kind: Kind, labels: [String: String]) {
            guard row["t"] as? String == "field", let id = row["id"] as? String else { return nil }
            let label = row["label"] as? String ?? ""
            let placeholder = row["placeholder"] as? String ?? ""
            self.id = id
            self.label = label.isEmpty || (kind == .login && id == "username") ? placeholder : label
            switch id {
            case "email": self.placeholder = labels["emailHint"] ?? placeholder
            case "captchaAnswer": self.placeholder = labels["captchaHint"] ?? placeholder
            default: self.placeholder = placeholder == self.label ? "" : placeholder
            }
            value = row["value"] as? String ?? ""
            revision = row["rev"] as? String ?? ""
            secure = row["secure"] as? Bool == true
            maxLength = row["maxLength"] as? Int ?? 0
        }
    }

    struct Action: Identifiable {
        let id: String
        let label: String
        let enabled: Bool

        init?(_ button: [String: Any], label: String? = nil) {
            guard let id = button["id"] as? String else { return nil }
            self.id = id
            self.label = label ?? button["label"] as? String ?? ""
            enabled = button["enabled"] as? Bool != false
        }
    }

    let kind: Kind
    let labels: [String: String]
    let title: String
    let message: String?
    let error: String?
    let fields: [Field]
    let actions: [Action]
    let providers: [Action]
    let captchaPNG: String?
    let captchaStatus: String?

    init?(_ state: [String: Any]) {
        guard let labels = state["accountAuth"] as? [String: String],
              let name = labels["kind"], let kind = Kind(rawValue: name) else { return nil }
        self.kind = kind
        self.labels = labels
        title = state["title"] as? String ?? ""
        message = state["message"] as? String
        error = state["error"] as? String
        let rows = (state["groups"] as? [[String: Any]] ?? []).flatMap { $0["rows"] as? [[String: Any]] ?? [] }
        fields = rows.compactMap { Field($0, kind: kind, labels: labels) }
        var buttons = (state["buttons"] as? [[String: Any]] ?? []).compactMap { Action($0) }
        var providers: [Action] = []
        for row in rows where row["t"] as? String == "button" {
            for button in row["buttons"] as? [[String: Any]] ?? [] {
                if (button["id"] as? String)?.hasPrefix("oidc:") == true {
                    if let provider = Action(button, label: row["title"] as? String) { providers.append(provider) }
                } else if let action = Action(button) {
                    buttons.append(action)
                }
            }
        }
        let captcha = rows.first { $0["id"] as? String == "captchaAnswer" }
        if let captcha = captcha, let action = Action([
            "id": "captcha", "label": captcha["imageTip"] as? String ?? "",
            "enabled": captcha["imageEnabled"] as? Bool != false,
        ]) {
            buttons.append(action)
        }
        actions = buttons
        self.providers = providers
        captchaPNG = captcha?["image"] as? String
        captchaStatus = captcha?["imageText"] as? String
    }

    func action(_ id: String) -> Action? {
        actions.first { $0.id == id } ?? providers.first { $0.id == id }
    }
}

@available(macOS 11, *)
private final class MdAuthSheetModel: ObservableObject {
    @Published private(set) var form: MdAuthForm
    private var drafts: [String: String] = [:]
    private let send: (String, Any?) -> Void

    init(form: MdAuthForm, send: @escaping (String, Any?) -> Void) {
        self.form = form
        self.send = send
        update(form)
    }

    func update(_ next: MdAuthForm) {
        // Updates to errors and provider availability must leave edits alone.
        // A new CAPTCHA or verification attempt replaces the old response.
        let revisions = form.kind == next.kind
            ? Dictionary(form.fields.map { ($0.id, $0.revision) }, uniquingKeysWith: { _, last in last }) : [:]
        var nextDrafts: [String: String] = [:]
        for field in next.fields {
            nextDrafts[field.id] = (revisions[field.id] == field.revision ? drafts[field.id] : nil) ?? field.value
        }
        drafts = nextDrafts
        form = next
    }

    func text(for field: MdAuthForm.Field) -> Binding<String> {
        let id = field.id, revision = field.revision, kind = form.kind
        return Binding(get: { self.drafts[id] ?? "" }, set: { value in
            guard self.form.kind == kind,
                  self.form.fields.contains(where: { $0.id == id && $0.revision == revision }) else { return }
            self.drafts[id] = value
        })
    }

    func activate(_ id: String) {
        guard form.action(id)?.enabled == true else { return }
        send(id, id == form.kind.submit ? ["fields": drafts] : nil)
    }
}

@available(macOS 11, *)
private enum MdAuthStyle {
    static let surface = Color(MdPalette.surface)
    static let text = Color(MdPalette.color(0x1C2320, 0xFFFFFF))
    static let secondary = Color(MdPalette.color(0x5C6660, 0xAFB8B2))
    static let muted = Color(MdPalette.color(0x8A938D, 0xAFB8B2))
    static let fill = Color(MdPalette.color(0xF3F4F1, 0x303036))
    static let outline = Color(MdPalette.color(0xE2E5E0, 0x454752))
    static let alternate = Color(MdPalette.color(0xE6E8E3, 0x3B3E40))
    static let captcha = Color(MdPalette.color(0xE9ECE6, 0x3B3E40))
    static let green = Color(MdPalette.rgb(0x16825D))
    static let link = Color(MdPalette.color(0x16825D, 0x83CCAA))
}

@available(macOS 11, *)
private struct MdAuthOverlay: View {
    @ObservedObject var model: MdAuthSheetModel
    let cornerRadius: CGFloat

    @State private var revealed = false
    private var form: MdAuthForm { model.form }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(Color(MdPalette.rgb(0x1C2320, 0.32)))
                    .accessibilityHidden(true)
                ScrollView {
                    card
                        .padding(16)
                        .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                }
            }
        }
        .onChange(of: form.kind) { _ in revealed = false }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: form.kind == .register ? 12 : 14) {
            header
            if let message = form.message, !message.isEmpty { caption(message, color: MdAuthStyle.secondary) }
            ForEach(form.fields) { field in fieldRow(field) }
            if let error = form.error, !error.isEmpty { caption(error, color: Color(MdPalette.danger)) }
            if let submit = form.action(form.kind.submit) {
                pill(submit, label: submit.label, primary: true)
                    .keyboardShortcut(.defaultAction)
            }
            switch form.kind {
            case .login: loginOptions
            case .register: switchAccount("login")
            case .verification:
                if let back = form.action("back") { link(back) }
            }
        }
        .padding(24)
        .frame(maxWidth: 400)
        .background(RoundedRectangle(cornerRadius: 18).fill(MdAuthStyle.surface))
        .shadow(color: Color(MdPalette.rgb(0x141F1A, 0.25)), radius: 18, y: 12)
        .id(form.kind)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(verbatim: form.title)
                .font(.system(size: 18, weight: .bold))
                .foregroundColor(MdAuthStyle.text)
                .accessibilityAddTraits(.isHeader)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let close = form.action(form.kind.cancel) {
                Button { model.activate(close.id) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(MdAuthStyle.muted)
                        .frame(width: 18, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(Text(verbatim: close.label))
                .help(Text(verbatim: close.label))
            }
        }
        .frame(minHeight: 22)
    }

    @ViewBuilder private var loginOptions: some View {
        switchAccount("register")
        if let copy = form.action("copy") { pill(copy, label: copy.label) }
        if let retry = form.action("retry") { link(retry) }
        if let browser = form.labels["browser"], !form.providers.isEmpty {
            if form.action("login") != nil {
                HStack(spacing: 10) {
                    Rectangle().fill(MdAuthStyle.outline).frame(height: 1)
                    Text(verbatim: form.labels["or"] ?? "").font(.system(size: 12))
                        .foregroundColor(MdAuthStyle.muted)
                    Rectangle().fill(MdAuthStyle.outline).frame(height: 1)
                }
                .frame(height: 14)
                .accessibilityHidden(true)
            }
            if form.providers.count == 1, let provider = form.providers.first {
                pill(provider, label: browser).help(Text(verbatim: provider.label))
            } else {
                Menu {
                    ForEach(form.providers) { provider in
                        Button(provider.label) { model.activate(provider.id) }.disabled(!provider.enabled)
                    }
                } label: {
                    pillLabel(browser, primary: false)
                }
                .menuStyle(BorderlessButtonMenuStyle())
                .disabled(!form.providers.contains { $0.enabled })
            }
        }
        if let note = form.labels["note"] { caption(note, color: MdAuthStyle.muted).frame(minHeight: 36, alignment: .topLeading) }
    }

    @ViewBuilder private func switchAccount(_ id: String) -> some View {
        if let action = form.action(id), let prompt = form.labels["switchPrompt"] {
            HStack(spacing: 4) {
                Text(verbatim: prompt).font(.system(size: 13)).foregroundColor(MdAuthStyle.secondary)
                link(action, size: 13, weight: .bold)
            }
            .frame(maxWidth: .infinity, minHeight: 16)
        }
    }

    private func caption(_ text: String, color: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 12))
            .foregroundColor(color)
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func pill(_ action: MdAuthForm.Action, label: String, primary: Bool = false) -> some View {
        Button { model.activate(action.id) } label: { pillLabel(label, primary: primary) }
            .buttonStyle(PlainButtonStyle())
            .disabled(!action.enabled)
            .opacity(action.enabled ? 1 : 0.55)
    }

    private func pillLabel(_ label: String, primary: Bool) -> some View {
        Text(verbatim: label)
            .font(.system(size: 13, weight: .bold))
            .foregroundColor(primary ? .white : MdAuthStyle.text)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(Capsule().fill(primary ? MdAuthStyle.green : MdAuthStyle.alternate))
            .contentShape(Capsule())
    }

    private func link(_ action: MdAuthForm.Action, size: CGFloat = 12, weight: Font.Weight = .regular) -> some View {
        Button { model.activate(action.id) } label: {
            Text(verbatim: action.label)
                .font(.system(size: size, weight: weight))
                .foregroundColor(MdAuthStyle.link)
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(!action.enabled)
        .opacity(action.enabled ? 1 : 0.55)
    }

    private func fieldRow(_ field: MdAuthForm.Field) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: field.label)
                .font(.system(size: 12))
                .foregroundColor(MdAuthStyle.secondary)
                .frame(height: 14)
                .accessibilityHidden(true)
            if field.id == "captchaAnswer", let refresh = form.action("captcha") {
                HStack(spacing: 8) {
                    input(field, height: 39)
                    captcha(refresh)
                }
                HStack(spacing: 8) {
                    link(refresh)
                    Spacer(minLength: 0)
                    if let web = form.action("web") { link(web) }
                }
                .frame(minHeight: 14)
            } else {
                input(field, height: field.id == "email" ? 39 : 41)
            }
        }
    }

    private func input(_ field: MdAuthForm.Field, height: CGFloat) -> some View {
        let canReveal = field.secure && field.id == "password"
        let secure = field.secure && !(canReveal && revealed)
        let visibility = form.labels[revealed ? "hidePassword" : "showPassword"] ?? ""
        return HStack(spacing: 8) {
            MdAuthTextField(text: model.text(for: field), field: field, secure: secure,
                            autofocus: form.fields.first?.id == field.id,
                            submit: { model.activate(form.kind.submit) }, cancel: { model.activate(form.kind.cancel) })
                .id(secure)
                .frame(minWidth: 0, maxWidth: .infinity)
                .frame(height: 23)
            if canReveal {
                Button { revealed.toggle() } label: {
                    Image(systemName: revealed ? "eye.slash" : "eye")
                        .font(.system(size: 13))
                        .foregroundColor(MdAuthStyle.muted)
                        .frame(width: 16, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel(Text(verbatim: visibility))
                .help(Text(verbatim: visibility))
            }
        }
        .padding(.horizontal, 13)
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: 10).fill(MdAuthStyle.fill))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(MdAuthStyle.outline).allowsHitTesting(false))
    }

    private func captcha(_ refresh: MdAuthForm.Action) -> some View {
        Button { model.activate(refresh.id) } label: {
            Group {
                if let encoded = form.captchaPNG, let bytes = Data(base64Encoded: encoded), let image = NSImage(data: bytes) {
                    Image(nsImage: image).resizable().scaledToFit().frame(width: 96, height: 28)
                } else {
                    Text(verbatim: form.captchaStatus ?? "")
                        .font(.system(size: 12))
                        .foregroundColor(MdAuthStyle.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .frame(width: 96, height: 40)
            .background(RoundedRectangle(cornerRadius: 8).fill(MdAuthStyle.captcha))
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(!refresh.enabled)
        .accessibilityLabel(Text(verbatim: refresh.label))
        .help(Text(verbatim: refresh.label))
    }
}

@available(macOS 11, *)
private struct MdAuthTextField: NSViewRepresentable {
    @Binding var text: String
    let field: MdAuthForm.Field
    let secure: Bool
    let autofocus: Bool
    let submit: () -> Void
    let cancel: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        let control = secure ? NSSecureTextField(frame: .zero) : NSTextField(frame: .zero)
        control.isBezeled = false
        control.drawsBackground = false
        control.font = .systemFont(ofSize: 14)
        control.textColor = MdPalette.color(0x1C2320, 0xFFFFFF)
        control.cell?.usesSingleLineMode = true
        control.cell?.isScrollable = true
        control.delegate = context.coordinator
        if autofocus {
            DispatchQueue.main.async { [weak control] in
                if let control = control { control.window?.makeFirstResponder(control) }
            }
        }
        return control
    }

    func updateNSView(_ control: NSTextField, context: Context) {
        let changedRevision = context.coordinator.input.field.revision != field.revision
        control.placeholderAttributedString = NSAttributedString(string: field.placeholder, attributes: [
            .font: NSFont.systemFont(ofSize: 14), .foregroundColor: MdPalette.color(0x8A938D, 0xAFB8B2),
        ])
        control.setAccessibilityLabel(field.label)
        if let editor = control.currentEditor() as? NSTextView {
            if changedRevision {
                editor.unmarkText()
                editor.string = text
            }
        } else if control.stringValue != text {
            control.stringValue = text
        }
        context.coordinator.input = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(input: self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var input: MdAuthTextField

        init(input: MdAuthTextField) { self.input = input }

        func controlTextDidChange(_ notification: Notification) {
            guard let control = notification.object as? NSTextField else { return }
            saveText(control)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let control = notification.object as? NSTextField else { return }
            saveText(control)
        }

        private func saveText(_ control: NSTextField) {
            let editor = control.currentEditor() as? NSTextView
            guard editor?.hasMarkedText() != true else { return }
            let value = editor?.string ?? control.stringValue
            let maxLength = input.field.maxLength
            if maxLength > 0, value.count > maxLength {
                let limited = String(value.prefix(maxLength))
                if let editor = editor { editor.string = limited } else { control.stringValue = limited }
                input.text = limited
                NSSound.beep()
            } else {
                input.text = value
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText(), let control = control as? NSTextField else { return false }
            switch command {
            case #selector(NSResponder.insertNewline(_:)):
                saveText(control)
                input.submit()
            case #selector(NSResponder.cancelOperation(_:)):
                input.cancel()
            default: return false
            }
            return true
        }
    }
}
