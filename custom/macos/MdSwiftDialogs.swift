import CoreText
import SwiftUI

@available(macOS 11, *)
private enum MdDialogColors {
    static let panel = Color(MdPalette.color(0xF2F3F0, 0x252925))
    static let mint = Color(MdPalette.color(0xDCEFE6, 0x293D34))
    static let accent = Color(MdDeviceGridStyle.green)
    static let ink = Color(MdDeviceGridStyle.ink)
    static let muted = Color(MdDeviceGridStyle.muted)
    static let amber = Color(MdPalette.color(0x9A620C, 0xFFCB77))
    static let amberFill = Color(MdPalette.color(0xFAEFDA, 0x453522))
    static let red = Color(MdPalette.color(0xC2412D, 0xFFA48D))
    static let redFill = Color(MdPalette.color(0xFBE4DF, 0x582F2A))
}

@available(macOS 11, *)
private struct MdSwiftDialogHeading: View {
    let title: String
    var detail = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title).font(.system(size: 18, weight: .bold))
                .foregroundColor(MdDialogColors.ink).accessibilityAddTraits(.isHeader)
            if !detail.isEmpty {
                Text(verbatim: detail).font(.system(size: 13)).foregroundColor(MdDialogColors.muted)
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

@available(macOS 11, *)
private struct MdSwiftDialogIcon: View {
    let symbol: String
    var side: CGFloat = 44
    var warning = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: side == 44 ? 19 : 24, weight: .medium))
            .foregroundColor(warning ? MdDialogColors.amber : MdDialogColors.accent)
            .frame(width: side, height: side)
            .background(Circle().fill(warning ? MdDialogColors.amberFill : MdDialogColors.mint))
            .accessibilityHidden(true)
    }
}

@available(macOS 11, *)
private final class MdSwiftLockPage: MdNativePage {
    private let model = MdSwiftLockState()

    override var kind: String { "lock" }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let host = NSHostingView(rootView: MdSwiftLockCover(
            model: model, canFocusPin: { [weak self] in self?.shell?.blocked == false }
        ) { [weak self] pin in
            guard let self = self, self.model.state["busy"] as? Bool != true else { return }
            self.shell?.unlockSwiftLock(from: self, state: self.model.state, pin: pin)
        })
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        if #available(macOS 13, *) { host.sizingOptions = [] }
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func update(_ state: [String: Any]) { model.state = state }
    override var mouseDownCanMoveWindow: Bool { true }
}

@available(macOS 11, *)
private final class MdSwiftLockState: ObservableObject {
    @Published var state: [String: Any] = [:]
}

@available(macOS 11, *)
private struct MdSwiftLockCover: View {
    @ObservedObject var model: MdSwiftLockState
    let canFocusPin: () -> Bool
    let unlock: (String?) -> Void

    var body: some View {
        let state = model.state
        let label = state["unlock"] as? String ?? ""
        let busy = state["busy"] as? Bool == true
        VStack(spacing: 14) {
            MdSwiftDialogIcon(symbol: "lock", side: 64)
            Text(verbatim: state["title"] as? String ?? "").font(.system(size: 22, weight: .bold))
                .foregroundColor(MdDialogColors.ink).accessibilityAddTraits(.isHeader)
            Text(verbatim: state["desc"] as? String ?? "").font(.system(size: 13))
                .foregroundColor(MdDialogColors.muted).multilineTextAlignment(.center)
                .lineSpacing(4).frame(maxWidth: 420)
                .fixedSize(horizontal: false, vertical: true)
            if let pinLabel = state["pinLabel"] as? String {
                MdSwiftLockPinEntry(label: pinLabel, unlockLabel: label, busy: busy,
                                    blocked: !canFocusPin(), canFocus: canFocusPin) { unlock($0) }
                    .frame(maxWidth: 280)
            } else if busy {
                ProgressView().controlSize(.small).accessibilityLabel(Text(verbatim: label)).frame(height: 34)
            } else {
                Button(label) { unlock(nil) }
                    .buttonStyle(MdRemoteDialogButtonStyle(role: .primary, fullWidth: true))
                    .frame(maxWidth: 280)
            }
            if let error = state["error"] as? String, !error.isEmpty {
                Text(verbatim: error).font(.system(size: 12)).foregroundColor(MdDialogColors.red)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MdDialogColors.panel)
    }
}

@available(macOS 11, *)
private struct MdSwiftLockPinEntry: View {
    let label: String
    let unlockLabel: String
    let busy: Bool
    let blocked: Bool
    let canFocus: () -> Bool
    let unlock: (String) -> Void
    @State private var pin = ""

    var body: some View {
        VStack(spacing: 10) {
            MdRemotePasswordField(text: $pin, placeholder: label, secure: true, submit: verify, canFocus: canFocus)
                // Recreate only the field so it can request focus when the dialog closes.
                .id(blocked)
                .frame(height: 24).padding(.horizontal, 12).frame(height: 40)
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(MdDeviceGridStyle.border)))
            Button(unlockLabel, action: verify)
                .buttonStyle(MdRemoteDialogButtonStyle(role: .primary, fullWidth: true))
                .keyboardShortcut(.defaultAction)
                .disabled(blocked || busy || pin.isEmpty)
        }
    }

    private func verify() {
        guard !busy, !pin.isEmpty else { return }
        unlock(pin)
    }
}

@available(macOS 11, *)
private struct MdSwiftUpdateNotes: NSViewRepresentable {
    let lines: [[String: Any]]

    final class Coordinator {
        var shownNotes: NSArray?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        if let text = scroll.documentView as? NSTextView {
            text.drawsBackground = false
            text.isEditable = false
            text.isSelectable = true
            text.textContainer?.lineFragmentPadding = 0
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? NSTextView,
              context.coordinator.shownNotes?.isEqual(to: lines) != true else { return }
        context.coordinator.shownNotes = NSArray(array: lines)
        text.textStorage?.setAttributedString(Self.notesText(lines))
        text.scroll(.zero)
    }

    private static let webLinks = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    private static func notesText(_ lines: [[String: Any]]) -> NSAttributedString {
        let text = NSMutableAttributedString(attributedString:
            MdUpdateSheetView.notesText(lines, bullet: "•  ", protectLinkDestinations: true))
        let source = text.string as NSString
        let matches = MdUpdateSheetView.markdownLinks?.matches(in: text.string,
            range: NSRange(location: 0, length: source.length)) ?? []
        for match in matches.reversed() {
            guard text.attribute(.backgroundColor, at: match.range.location, effectiveRange: nil) == nil,
                  let url = URL(string: source.substring(with: match.range(at: 2))), url.host != nil else { continue }
            let label = NSMutableAttributedString(attributedString: text.attributedSubstring(from: match.range(at: 1)))
            label.addAttribute(.link, value: url, range: NSRange(location: 0, length: label.length))
            text.replaceCharacters(in: match.range, with: label)
        }
        let urls = webLinks?.matches(in: text.string, range: NSRange(location: 0, length: text.length)) ?? []
        for match in urls {
            guard let url = match.url, let scheme = url.scheme, ["http", "https"].contains(scheme.lowercased()),
                  text.attribute(.backgroundColor, at: match.range.location, effectiveRange: nil) == nil,
                  text.attribute(.link, at: match.range.location, effectiveRange: nil) == nil else { continue }
            text.addAttribute(.link, value: url, range: match.range)
        }
        return text
    }
}

@available(macOS 11, *)
private enum MdSwiftDialogKind {
    case update, wakeSetup, vaultUnlock

    init?(_ state: [String: Any]) {
        if state["update"] is [String: Any] { self = .update; return }
        if state["wakeSetup"] as? Bool == true { self = .wakeSetup; return }
        if state["vaultUnlock"] as? Bool == true { self = .vaultUnlock; return }
        return nil
    }

    var size: NSSize {
        switch self {
        case .update: return NSSize(width: 420, height: 354)
        case .wakeSetup: return NSSize(width: 480, height: 491)
        case .vaultUnlock: return NSSize(width: 400, height: 307)
        }
    }
}

@available(macOS 11, *)
private final class MdSwiftDialogModel: ObservableObject {
    @Published var state: [String: Any]
    let send: (String, Any?) -> Void

    init(_ state: [String: Any], send: @escaping (String, Any?) -> Void) {
        self.state = state
        self.send = send
    }
}

@available(macOS 11, *)
private final class MdSwiftDialogHost: NSView {
    let kind: MdSwiftDialogKind
    let model: MdSwiftDialogModel

    init(kind: MdSwiftDialogKind, state: [String: Any], send: @escaping (String, Any?) -> Void) {
        self.kind = kind
        model = MdSwiftDialogModel(state, send: send)
        super.init(frame: NSRect(origin: .zero, size: kind.size))
        let host = NSHostingView(rootView: MdSwiftFormDialog(kind: kind, model: model))
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        if #available(macOS 13, *) { host.sizingOptions = [] }
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

@available(macOS 11, *)
private struct MdSwiftDialogAction: Identifiable {
    let id: String
    let label: String
    let enabled: Bool
    let primary: Bool
    let cancel: Bool

    init?(_ state: [String: Any]) {
        guard let id = state["id"] as? String, let label = state["label"] as? String else { return nil }
        self.id = id
        self.label = label
        enabled = state["enabled"] as? Bool != false
        primary = state["primary"] as? Bool == true
        cancel = state["cancel"] as? Bool == true
    }
}

@available(macOS 11, *)
private struct MdSwiftFormDialog: View {
    let kind: MdSwiftDialogKind
    @ObservedObject var model: MdSwiftDialogModel
    @State private var secret = ""
    @State private var revealed = false

    private var buttons: [MdSwiftDialogAction] {
        let actions = (model.state["buttons"] as? [[String: Any]] ?? []).compactMap(MdSwiftDialogAction.init)
        if kind == .update, actions.contains(where: { $0.id == "cancelDownload" }) {
            return Array(actions.reversed())
        }
        return actions
    }

    private var groups: [[String: Any]] { model.state["groups"] as? [[String: Any]] ?? [] }
    private var title: String { model.state["title"] as? String ?? "" }
    private var detail: String { model.state["message"] as? String ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch kind {
                    case .update: updateBody(model.state["update"] as? [String: Any] ?? [:])
                    case .wakeSetup: wakeBody
                    case .vaultUnlock: secretBody
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !buttons.isEmpty {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    ForEach(buttons.filter { !["join", "forgot"].contains($0.id) }) { action in
                        let role: MdRemoteDialogButtonStyle.Role = action.id == "cancelDownload" ? .dangerQuiet
                            : action.primary && action.id != "close" ? .primary : .neutral
                        if action.cancel || action.id == "done" {
                            button(action, role: role).keyboardShortcut(.cancelAction)
                        } else if action.primary {
                            button(action, role: role).keyboardShortcut(.defaultAction)
                        } else {
                            button(action, role: role)
                        }
                    }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(MdDeviceGridStyle.surface))
    }

    private func button(_ action: MdSwiftDialogAction, role: MdRemoteDialogButtonStyle.Role) -> some View {
        Button(action.label) { send(action.id) }
            .buttonStyle(MdRemoteDialogButtonStyle(role: role))
            .disabled(!action.enabled || (usesSecret(action.id) && secret.isEmpty))
    }

    private func usesSecret(_ id: String) -> Bool {
        kind == .vaultUnlock && id == "unlock"
    }

    private func send(_ id: String) {
        guard buttons.contains(where: { $0.id == id && $0.enabled }) else { return }
        if usesSecret(id) {
            guard !secret.isEmpty else { return }
            let entered = secret
            secret = ""
            revealed = false
            model.send(id, ["fields": ["passphrase": entered]])
        } else {
            secret = ""
            revealed = false
            model.send(id, nil)
        }
    }

    private func updateBody(_ update: [String: Any]) -> some View {
        let notes = update["notes"] as? [[String: Any]] ?? []
        let versions = update["versionPath"] as? String
        let progress = (update["progress"] as? NSNumber)?.doubleValue
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                MdSwiftDialogIcon(symbol: "arrow.down.to.line")
                VStack(alignment: .leading, spacing: 3) {
                    MdSwiftDialogHeading(title: update["title"] as? String ?? "")
                    if let versions = versions, update["progressText"] != nil {
                        Text(verbatim: versions)
                            .font(.system(size: 13, design: .monospaced)).foregroundColor(MdDialogColors.muted)
                    } else if let subtitle = update["subtitle"] as? String {
                        Text(verbatim: subtitle).font(.system(size: 13)).foregroundColor(MdDialogColors.muted)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                if let label = update["notesTitle"] as? String {
                    Text(verbatim: label).font(.system(size: 12, weight: .semibold)).foregroundColor(MdDialogColors.muted)
                }
                MdSwiftUpdateNotes(lines: notes).frame(height: 69)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 12).fill(MdDialogColors.panel))
            if let status = update["progressText"] as? String {
                VStack(spacing: 6) {
                    HStack {
                        Text(verbatim: status)
                        Spacer()
                        if let progress = progress, progress.isFinite {
                            Text(verbatim: "\(Int(min(1, max(0, progress)) * 100))%")
                                .font(.system(size: 12).monospacedDigit())
                        }
                    }
                    .font(.system(size: 12)).foregroundColor(MdDialogColors.muted)
                    if let progress = progress, progress.isFinite {
                        ProgressView(value: min(1, max(0, progress)))
                            .progressViewStyle(LinearProgressViewStyle(tint: MdDialogColors.accent))
                            .accessibilityLabel(Text(verbatim: status))
                    } else {
                        ProgressView().progressViewStyle(LinearProgressViewStyle())
                            .accessibilityLabel(Text(verbatim: status))
                    }
                }
            }
            if let note = update["note"] as? String, !note.isEmpty {
                let warning = update["noteTone"] as? String == "warn"
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    if warning { Image(systemName: "exclamationmark.triangle").accessibilityHidden(true) }
                    if update["spinner"] as? Bool == true { ProgressView().controlSize(.small) }
                    Text(verbatim: note).fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 12)).foregroundColor(warning ? MdDialogColors.amber : MdDialogColors.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(warning ? MdDialogColors.amberFill : MdDialogColors.panel))
            }
        }
    }

    private var secretBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            MdSwiftDialogIcon(symbol: "shield")
            MdSwiftDialogHeading(title: title, detail: detail)
            HStack(spacing: 8) {
                let fields = groups.first?["rows"] as? [[String: Any]]
                let placeholder = fields?.first?["placeholder"] as? String ?? title
                MdRemotePasswordField(text: $secret, placeholder: placeholder, secure: !revealed,
                                      submit: { send("unlock") }, cancel: { send("cancel") })
                    .id(revealed).frame(height: 24)
                Button { revealed.toggle() } label: {
                    Image(systemName: revealed ? "eye.slash" : "eye").foregroundColor(MdDialogColors.muted)
                        .frame(width: 22, height: 28)
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel(Text(verbatim: model.state[revealed ? "hideSecret" : "showSecret"] as? String ?? ""))
            }
            .padding(.horizontal, 12).frame(height: 40)
            .background(RoundedRectangle(cornerRadius: 10).fill(MdDialogColors.panel))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(MdDeviceGridStyle.border)))
            if let error = model.state["error"] as? String, !error.isEmpty {
                Text(verbatim: error).font(.system(size: 12)).foregroundColor(MdDialogColors.red)
            }
            HStack {
                ForEach(buttons.filter { ["join", "forgot"].contains($0.id) }) { action in
                    if action.id == "forgot" { Spacer() }
                    Button(action.label) { send(action.id) }
                        .buttonStyle(PlainButtonStyle())
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(action.id == "join" ? MdDialogColors.accent : MdDialogColors.muted)
                        .disabled(!action.enabled)
                }
            }
        }
    }

    private var wakeBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                MdSwiftDialogHeading(title: title, detail: model.state["description"] as? String ?? "")
                Spacer(minLength: 0)
                if model.state["busy"] as? Bool == true { ProgressView().controlSize(.small) }
            }
            if !detail.isEmpty {
                Text(verbatim: detail).font(.system(size: 13)).foregroundColor(MdDialogColors.muted)
            }
            ForEach(groups.indices, id: \.self) { index in
                wakeGroup(groups[index])
            }
        }
    }

    private func wakeGroup(_ group: [String: Any]) -> some View {
        let rows = group["rows"] as? [[String: Any]] ?? []
        let manual = group["manual"] as? Bool == true
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: group["header"] as? String ?? "")
                .font(.system(size: 13, weight: .semibold)).foregroundColor(MdDialogColors.muted)
            ForEach(rows.indices, id: \.self) { index in
                if manual {
                    Text(verbatim: rows[index]["title"] as? String ?? "")
                        .font(.system(size: 12)).foregroundColor(MdDialogColors.muted)
                } else {
                    if index > 0 { Divider() }
                    wakeRow(rows[index])
                }
            }
        }
        .padding(manual ? 12 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(manual ? MdDialogColors.panel : Color.clear))
    }

    private func wakeRow(_ row: [String: Any]) -> some View {
        let tone = row["badgeTone"] as? String
        let colors: (Color, Color)
        let symbol: String
        switch tone {
        case "ok":
            colors = (Color(MdDeviceGridStyle.deepGreen), MdDialogColors.mint)
            symbol = "checkmark"
        case "warn":
            colors = (MdDialogColors.amber, MdDialogColors.amberFill)
            symbol = "exclamationmark.triangle"
        case "danger":
            colors = (MdDialogColors.red, MdDialogColors.redFill)
            symbol = "exclamationmark.triangle"
        default:
            colors = (MdDialogColors.muted, MdDialogColors.panel)
            symbol = "questionmark.circle"
        }
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundColor(colors.0).frame(width: 16).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: row["title"] as? String ?? "").font(.system(size: 13))
                    .foregroundColor(MdDialogColors.ink)
                if let desc = row["desc"] as? String, !desc.isEmpty {
                    Text(verbatim: desc).font(.system(size: 12)).foregroundColor(MdDialogColors.muted)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let status = row["badge"] as? String {
                Text(verbatim: status).font(.system(size: 11, weight: .semibold)).foregroundColor(colors.0)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 6).fill(colors.1))
            }
        }
        .padding(.vertical, 6)
    }
}

@available(macOS 11, *)
private final class MdSwiftIdentitySheet: NSWindow {
    private var answered = false

    override var canBecomeKey: Bool { true }

    static func make(_ args: [String: Any], over owner: NSWindow) -> MdSwiftIdentitySheet? {
        guard let data = args["lanVerification"] as? [String: Any], let title = args["title"] as? String,
              let buttons = args["buttons"] as? [String], buttons.count == 2,
              args["cancel"] as? Int == 0, let message = data["intro"] as? String,
              let help = data["guidance"] as? String else { return nil }
        let panel = MdSwiftIdentitySheet(contentRect: owner.frame, styleMask: .borderless,
                                         backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.title = title
        panel.contentView = NSHostingView(rootView: MdSwiftIdentityDialog(
            title: title, message: message, help: help, fingerprint: data["fingerprint"] as? String,
            fingerprintLabel: data["fingerprintLabel"] as? String ?? "", buttons: buttons,
            windowCornerRadius: owner.styleMask.contains(.fullScreen) ? 0 : 12
        ) { [weak panel] index in panel?.answer(index) })
        return panel
    }

    func present(on parent: NSWindow, over owner: NSWindow,
                 completion: @escaping (NSApplication.ModalResponse) -> Void) {
        let notifications = NotificationCenter.default
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            notifications.addObserver(self, selector: #selector(ownerFrameChanged(_:)), name: name, object: owner)
        }
        setFrame(owner.frame, display: false)
        parent.beginSheet(self) { [weak self] response in
            if let self = self { notifications.removeObserver(self) }
            completion(response)
        }
        // AppKit positions a sheet on attachment. The scrim uses the whole session window.
        setFrame(owner.frame, display: true)
    }

    @objc private func ownerFrameChanged(_ notification: Notification) {
        if let owner = notification.object as? NSWindow { setFrame(owner.frame, display: true) }
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.modifierFlags.intersection([.control, .command, .option]).isEmpty,
           [36, 53, 76].contains(event.keyCode) {
            answer(0)
            return
        }
        super.sendEvent(event)
    }

    private func answer(_ index: Int) {
        guard !answered, let owner = sheetParent else { return }
        answered = true
        let firstButton = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        owner.endSheet(self, returnCode: .init(rawValue: firstButton + index))
    }
}

@available(macOS 11, *)
private struct MdSwiftIdentityDialog: View {
    let title: String
    let message: String
    let help: String
    let fingerprint: String?
    let fingerprintLabel: String
    let buttons: [String]
    let windowCornerRadius: CGFloat
    let answer: (Int) -> Void

    var body: some View {
        GeometryReader { geometry in
            let width = min(420, max(0, geometry.size.width - 24))
            let height = min(378, max(0, geometry.size.height - 24))
            ZStack {
                RoundedRectangle(cornerRadius: windowCornerRadius)
                    .fill(Color(MdPalette.rgb(0x1C2320, 0.32)))
                    .accessibilityHidden(true)
                card(width: max(0, width - 48))
                    .frame(width: width, height: height)
                    .background(RoundedRectangle(cornerRadius: 18).fill(Color(MdDeviceGridStyle.surface)))
                    .shadow(color: .black.opacity(0.20), radius: 26, y: 12)
            }
        }
        .ignoresSafeArea()
    }

    private func card(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    MdSwiftDialogIcon(symbol: "exclamationmark.triangle", warning: true)
                    VStack(alignment: .leading, spacing: 6) {
                        MdIdentityText(value: title, font: MdIdentityFonts.sans(18, bold: true),
                                       width: width, lineHeight: 22)
                            .foregroundColor(MdDialogColors.ink).accessibilityAddTraits(.isHeader)
                        if !message.isEmpty {
                            MdIdentityText(value: message, font: MdIdentityFonts.sans(13), width: width, lineHeight: 20)
                                .foregroundColor(MdDialogColors.muted)
                        }
                    }
                    if let fingerprint = fingerprint, !fingerprint.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            let textWidth = max(0, width - 28)
                            MdIdentityText(value: fingerprintLabel, font: MdIdentityFonts.sans(12),
                                           width: textWidth, lineHeight: 14)
                                .foregroundColor(MdDialogColors.muted)
                            MdIdentityText(value: fingerprint, font: MdIdentityFonts.mono(14),
                                           width: textWidth, lineHeight: 22)
                                .foregroundColor(MdDialogColors.ink)
                        }
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(MdPalette.color(0xF3F4F1, 0x252925))))
                    }
                    MdIdentityText(value: help, font: MdIdentityFonts.sans(12), width: width, lineHeight: 18)
                        .foregroundColor(MdDialogColors.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(buttons[1]) { answer(1) }.buttonStyle(MdIdentityButtonStyle(primary: false))
                Button(buttons[0]) { answer(0) }.buttonStyle(MdIdentityButtonStyle(primary: true))
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
    }
}

@available(macOS 11, *)
private struct MdIdentityText: View {
    let value: String
    let font: CTFont
    let width: CGFloat
    let lineHeight: CGFloat

    var body: some View {
        let lines = wrappedLines()
        VStack(alignment: .leading, spacing: 0) {
            ForEach(lines.indices, id: \.self) { index in
                Text(verbatim: lines[index]).font(Font(font))
                    .fixedSize(horizontal: true, vertical: true)
                    .frame(height: lineHeight)
            }
        }
        .frame(width: width, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: value))
    }

    private func wrappedLines() -> [String] {
        let source = value as NSString
        let text = NSAttributedString(string: value, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        let typesetter = CTTypesetterCreateWithAttributedString(text)
        var lines: [String] = []
        var start = 0
        while start < source.length {
            let count = CTTypesetterSuggestLineBreak(typesetter, start, Double(width))
            let length = count > 0 ? count : source.rangeOfComposedCharacterSequence(at: start).length
            lines.append(source.substring(with: NSRange(location: start, length: length))
                .trimmingCharacters(in: .whitespacesAndNewlines))
            start += length
        }
        return lines
    }
}

@available(macOS 11, *)
private struct MdIdentityButtonStyle: ButtonStyle {
    let primary: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Font(MdIdentityFonts.sans(13, bold: true)))
            .foregroundColor(primary ? .white : MdDialogColors.ink)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 18)
            .frame(minWidth: 88)
            .frame(height: 34)
            .background(Capsule().fill(Color(primary ? MdPalette.rgb(0x16825D) : MdDeviceGridStyle.track)))
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

private enum MdIdentityFonts {
    private static let regular = load("IdentitySans-Regular")
    private static let bold = load("IdentitySans-Bold")
    private static let monospaced = load("JetBrainsMono-Regular")

    static func sans(_ size: CGFloat, bold: Bool = false) -> CTFont {
        if let font = bold ? Self.bold : regular { return CTFontCreateWithGraphicsFont(font, size, nil, nil) }
        return CTFontCreateUIFontForLanguage(bold ? .emphasizedSystem : .system, size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
    }

    static func mono(_ size: CGFloat) -> CTFont {
        if let font = monospaced { return CTFontCreateWithGraphicsFont(font, size, nil, nil) }
        return CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
    }

    private static func load(_ name: String) -> CGFont? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "ttf", subdirectory: "IdentityFonts"),
              let data = CGDataProvider(url: url as CFURL) else { return nil }
        return CGFont(data)
    }
}
