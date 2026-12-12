import Cocoa
import SwiftUI

private typealias MdSettingsValues = [String: Any]

@available(macOS 11, *)
final class MdSwiftSettingsController: NSViewController {
    private let model = MdSwiftSettingsModel()
    private let send: (String, Any?) -> Void
    private let back: () -> Void

    init(send: @escaping (String, Any?) -> Void, back: @escaping () -> Void) {
        self.send = send
        self.back = back
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        view = NSHostingView(rootView: MdSwiftSettingsView(model: model, send: send, back: back))
    }

    func update(_ values: [String: Any]) {
        model.update(values)
    }

    static func configure(_ window: NSWindow, screen: NSScreen?) {
        let visible = (screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 880)
        window.styleMask.insert(.resizable)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = MdSettingsStyle.canvas
        window.contentMinSize = NSSize(width: min(680, visible.width - 40), height: 360)
        window.setContentSize(NSSize(width: min(1280, visible.width - 40), height: min(800, visible.height - 80)))
        let frame = window.frame
        window.setFrameOrigin(NSPoint(x: visible.midX - frame.width / 2, y: visible.midY - frame.height / 2))
    }
}

@available(macOS 11, *)
private enum MdSettingsStyle {
    static let canvas = MdPalette.color(0xF3F4F1, 0x141816)
    static let card = Color(MdPalette.color(0xFFFFFF, 0x1D2220))
    static let border = Color(MdPalette.color(0xDADDDA, 0x2C3330))
    static let keyBorder = Color(MdPalette.color(0xDADDDA, 0x343B37))
    static let divider = Color(MdPalette.color(0xE9EBE7, 0x262C29))
    static let text = Color(MdPalette.color(0x1C2320, 0xE9EDEA))
    static let secondary = Color(MdPalette.color(0x5C6660, 0xA7B0AB))
    static let muted = Color(MdPalette.color(0x737D76, 0x7A847E))
    static let fill = Color(MdPalette.color(0xE4E7E1, 0x2A302D))
    static let off = Color(MdPalette.color(0xBFC6BD, 0x4A524E))
    static let switchKnob = Color(MdPalette.color(0xFFFFFF, 0x1D2220))
    static let accent = Color(MdPalette.color(0x16805D, 0x2FA678))
    static let accentText = Color(MdPalette.color(0x0E5F43, 0x6FD3A6))
    static let accentFill = Color(MdPalette.color(0xDAEFE5, 0x173A2C))
    static let link = Color(MdPalette.color(0x0E5F43, 0x4CC38A))
    static let onlineDevice = Color(MdPalette.color(0x16805D, 0x3C6E5A))
}

@available(macOS 11, *)
private final class MdSwiftSettingsModel: ObservableObject {
    @Published private(set) var values: MdSettingsValues = [:]
    private var draft = MdSettingsDraft()

    func update(_ next: MdSettingsValues) {
        if values["nativeCoreSettingsGrant"] as? Bool == true,
           next["nativeCoreSettingsGrant"] as? Bool != true {
            draft = MdSettingsDraft()
        }
        if next["tab"] as? String == "network" {
            draft.refresh(from: next["groups"] as? [MdSettingsValues] ?? [])
        }
        values = next
    }

    var fields: [String: String] { draft.fields }

    func field(_ id: String) -> Binding<String> {
        Binding(get: { self.draft.text(id) }, set: { self.draft.edit(id, $0) })
    }
}

private struct MdSettingsDraft {
    private struct Field {
        let revision: String
        let enabled: Bool
        var text: String
    }

    private var entries: [String: Field] = [:]

    var fields: [String: String] { entries.mapValues(\.text) }
    func text(_ id: String) -> String { entries[id]?.text ?? "" }

    mutating func edit(_ id: String, _ value: String) {
        if entries[id]?.enabled == true { entries[id]?.text = value }
    }

    mutating func refresh(from groups: [MdSettingsValues]) {
        var updated: [String: Field] = [:]
        for group in groups {
            let locked = group["locked"] as? Bool == true
            for row in group["rows"] as? [MdSettingsValues] ?? [] where row["t"] as? String == "field" {
                guard let id = row["id"] as? String, let revision = row["rev"] as? String else { continue }
                let enabled = !locked && row["enabled"] as? Bool != false
                if let old = entries[id], old.revision == revision, old.enabled == enabled {
                    updated[id] = old
                } else {
                    updated[id] = Field(revision: revision, enabled: enabled, text: row["value"] as? String ?? "")
                }
            }
        }
        entries = updated
    }
}

@available(macOS 11, *)
private struct MdSwiftSettingsView: View {
    @ObservedObject var model: MdSwiftSettingsModel
    let send: (String, Any?) -> Void
    let back: () -> Void

    private var values: MdSettingsValues { model.values }
    private var tab: String { values["tab"] as? String ?? "" }
    private var groups: [MdSettingsValues] { values["groups"] as? [MdSettingsValues] ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            header
            GeometryReader { geometry in
                let sidebarWidth: CGFloat = geometry.size.width >= 900 ? 176 : 132
                let contentWidth = max(0, geometry.size.width - sidebarWidth - 80)
                HStack(alignment: .top, spacing: 24) {
                    sidebar.frame(width: sidebarWidth)
                    ScrollView {
                        content(width: contentWidth)
                            .padding(.top, 4)
                            .padding(.bottom, 28)
                    }
                    .id(tab)
                }
                .padding(.horizontal, 28)
            }
        }
        .background(Color(MdSettingsStyle.canvas))
    }

    private var header: some View {
        HStack(spacing: 14) {
            Button(action: back) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(MdSettingsStyle.text)
                    .frame(width: 36, height: 36)
                    .background(RoundedRectangle(cornerRadius: 9).fill(MdSettingsStyle.fill))
            }
            .buttonStyle(PlainButtonStyle())
            .accessibilityLabel(Text(values["back"] as? String ?? "Back"))
            Text(values["title"] as? String ?? "")
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(MdSettingsStyle.text)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28)
        .frame(height: 64)
    }

    private var sidebar: some View {
        let tabs = values["tabs"] as? [MdSettingsValues] ?? []
        return VStack(spacing: 1) {
            ForEach(tabs.indices, id: \.self) { index in
                let item = tabs[index]
                let id = item["id"] as? String ?? ""
                let selected = id == tab
                let shape = RoundedRectangle(cornerRadius: 10)
                Button { send("_tab", id) } label: {
                    Text(item["label"] as? String ?? "")
                        .font(.system(size: 14, weight: selected ? .semibold : .regular))
                        .foregroundColor(selected ? MdSettingsStyle.text : MdSettingsStyle.secondary)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                        .background(shape.fill(selected ? MdSettingsStyle.card : Color.clear))
                        .overlay(shape.strokeBorder(selected ? MdSettingsStyle.border : Color.clear, lineWidth: 1))
                        .contentShape(shape)
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.top, 4)
    }

    private func content(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let lock = values["lock"] as? MdSettingsValues {
                lockBanner(lock)
            }
            if width >= (tab == "general" ? 900 : 740) {
                let columnWidth = (width - 16) / 2
                HStack(alignment: .top, spacing: 16) {
                    column(groups.filter { $0["column"] as? Int != 1 })
                        .frame(width: columnWidth)
                    column(groups.filter { $0["column"] as? Int == 1 })
                        .frame(width: columnWidth)
                }
            } else {
                column(groups)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func column(_ cards: [MdSettingsValues]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(cards.indices, id: \.self) { index in
                card(cards[index])
                    .id(cards[index]["layoutId"] as? String ?? String(index))
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func lockBanner(_ lock: MdSettingsValues) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "lock.fill")
                .foregroundColor(MdSettingsStyle.accentText)
            Text(lock["text"] as? String ?? "")
                .font(.system(size: 13))
                .foregroundColor(MdSettingsStyle.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            action(["id": lock["id"] as? String ?? "_unlock", "label": lock["button"] ?? "",
                    "primary": true])
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(MdSettingsStyle.accentFill))
    }

    private func card(_ group: MdSettingsValues) -> some View {
        let rows = (group["rows"] as? [MdSettingsValues] ?? []).filter { row in
            if #available(macOS 12, *) { return true }
            let id = row["id"] as? String ?? ""
            return id != "virtualDisplay" && !id.hasSuffix(":virtualDisplay")
        }
        let locked = group["locked"] as? Bool == true
        let shape = RoundedRectangle(cornerRadius: 14)
        return VStack(alignment: .leading, spacing: 0) {
            if let title = group["header"] as? String {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(MdSettingsStyle.text)
                        .accessibilityAddTraits(.isHeader)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let control = group["action"] as? MdSettingsValues {
                        action(control, locked: locked && control["allowWhileLocked"] as? Bool != true,
                               link: group["layoutId"] as? String == "relay")
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, tab == "general" ? 7 : 3)
            }
            if group["grid"] as? Bool == true {
                permissionRows(rows, locked: locked)
            } else {
                cardRows(rows, locked: locked)
            }
            if let footer = group["footer"] as? String, !footer.isEmpty {
                detail(footer)
                    .padding(.horizontal, 18)
                    .padding(.top, 3)
                    .padding(.bottom, 11)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(MdSettingsStyle.card))
        .overlay(shape.strokeBorder(MdSettingsStyle.border, lineWidth: 1).allowsHitTesting(false))
    }

    private func cardRows(_ rows: [MdSettingsValues], locked: Bool) -> some View {
        let fields = rows.contains { $0["t"] as? String == "field" }
        return VStack(spacing: 0) {
            ForEach(rows.indices, id: \.self) { index in
                if index > 0 && !fields {
                    Rectangle().fill(MdSettingsStyle.divider).frame(height: 1)
                }
                row(rows[index], locked: locked && rows[index]["allowWhileLocked"] as? Bool != true)
                    .help(Text(rows[index]["help"] as? String ?? ""))
            }
        }
    }

    private func permissionRows(_ rows: [MdSettingsValues], locked: Bool) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible())], spacing: 8) {
            ForEach(rows.indices, id: \.self) { index in
                HStack(spacing: 6) {
                    rowLabel(rows[index])
                    control(rows[index], locked: locked)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(MdSettingsStyle.canvas)))
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 14)
    }

    @ViewBuilder
    private func row(_ row: MdSettingsValues, locked: Bool) -> some View {
        let kind = row["t"] as? String
        if kind == "field" {
            field(row, locked: locked)
        } else if kind == "profile" {
            profile(row)
        } else if kind == "device" {
            device(row)
        } else if row["actionsFooter"] as? Bool == true ||
                    ((row["buttons"] as? [MdSettingsValues])?.count ?? 0) > 2 {
            VStack(alignment: .leading, spacing: 8) {
                rowLabel(row)
                actionButtons(row, locked: locked, footer: row["actionsFooter"] as? Bool == true)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
        } else {
            HStack(spacing: 10) {
                rowLabel(row)
                control(row, locked: locked)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, tab == "general" ? 9 : 8)
            .frame(minHeight: tab == "general" ? 48 : 44)
        }
    }

    private func profile(_ row: MdSettingsValues) -> some View {
        let name = row["title"] as? String ?? ""
        let handle = row["desc"] as? String ?? ""
        return HStack(alignment: .center, spacing: 14) {
            avatar(row)
            VStack(alignment: .leading, spacing: 5) {
                if let nickname = row["nickname"] as? MdSettingsValues,
                   let id = nickname["id"] as? String {
                    Button { send(id, nil) } label: {
                        Text(name).font(.system(size: 17, weight: .semibold))
                            .foregroundColor(MdSettingsStyle.text)
                            .lineLimit(1)
                    }
                    .buttonStyle(MdSettingsButtonStyle())
                    .help(nickname["label"] as? String ?? "")
                }
                detail(handle).lineLimit(1).help(handle)
                if let retry = row["retry"] as? MdSettingsValues {
                    action(retry, link: true)
                }
                actionButtons(row, locked: false)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let signOut = row["signOut"] as? MdSettingsValues { action(signOut) }
        }
        .padding(18)
        .frame(minHeight: 112)
    }

    private func avatar(_ row: MdSettingsValues) -> some View {
        ZStack {
            Circle().fill(MdSettingsStyle.accent)
            if let source = row["avatar"] as? String,
               let separator = source.firstIndex(of: ","),
               let data = Data(base64Encoded: String(source[source.index(after: separator)...])),
               let image = NSImage(data: data) {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Text(row["initial"] as? String ?? "")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundColor(.white)
            }
            if row["busy"] as? Bool == true {
                Circle().fill(Color.black.opacity(0.35))
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: 64, height: 64)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    private func device(_ row: MdSettingsValues) -> some View {
        let online = row["online"] as? Bool == true
        let statusColor = online ? MdSettingsStyle.accentText : MdSettingsStyle.muted
        return HStack(spacing: 12) {
            Image(systemName: row["symbol"] as? String ?? "desktopcomputer")
                .font(.system(size: 16))
                .foregroundColor(.white)
                .frame(width: 44, height: 30)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(online ? MdSettingsStyle.onlineDevice : MdSettingsStyle.off))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(row["title"] as? String ?? "")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(MdSettingsStyle.text)
                    if let tag = row["tag"] as? String { badge(tag) }
                }
                if let specs = row["desc"] as? String, !specs.isEmpty { detail(specs) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                Circle().fill(online ? MdSettingsStyle.accent : MdSettingsStyle.off)
                    .frame(width: 7, height: 7)
                Text(row["status"] as? String ?? "")
                    .font(.system(size: 12))
                    .foregroundColor(statusColor)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .frame(minHeight: 56)
    }

    private func field(_ row: MdSettingsValues, locked: Bool) -> some View {
        let id = row["id"] as? String ?? ""
        let label = row["label"] as? String ?? ""
        let enabled = !locked && row["enabled"] as? Bool != false
        return VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.system(size: 12)).foregroundColor(MdSettingsStyle.secondary)
            MdSettingsTextField(text: model.field(id), label: label, placeholder: row["placeholder"] as? String ?? "",
                                secure: row["secure"] as? Bool == true, enabled: enabled)
                .id(id)
                .frame(height: 20)
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(MdSettingsStyle.canvas)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(MdSettingsStyle.border, lineWidth: 1)
                    .allowsHitTesting(false))
                .opacity(enabled ? 1 : 0.65)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
    }

    private func rowLabel(_ row: MdSettingsValues) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let title = row["title"] as? String, !title.isEmpty {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundColor(row["muted"] as? Bool == true ? MdSettingsStyle.muted : MdSettingsStyle.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let description = row["desc"] as? String, !description.isEmpty {
                detail(description)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detail(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundColor(MdSettingsStyle.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func badge(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(MdSettingsStyle.accentText)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 6).fill(MdSettingsStyle.accentFill))
    }

    @ViewBuilder
    private func control(_ row: MdSettingsValues, locked: Bool) -> some View {
        let id = row["id"] as? String ?? ""
        let disabled = locked || row["enabled"] as? Bool == false || id.isEmpty
        switch row["t"] as? String {
        case "toggle":
            let on = row["value"] as? Bool == true
            let title = row["title"] as? String ?? ""
            Toggle(isOn: Binding(get: { on }, set: { send(id, $0) })) {
                Text(title)
            }
            .toggleStyle(MdSettingsSwitchStyle(
                title: title, knob: tab == "general" ? .white : MdSettingsStyle.switchKnob))
            .disabled(disabled)
        case "select":
            select(row, id: id, disabled: disabled)
        case "keys":
            keyCaps(row)
            actionButtons(row, locked: locked)
        case "info":
            readback(row)
            if let title = row["badge"] as? String { badge(title) }
        default:
            readback(row)
            actionButtons(row, locked: locked)
        }
    }

    @ViewBuilder
    private func readback(_ row: MdSettingsValues) -> some View {
        if let value = row["value"] as? String, !value.isEmpty {
            Text(value).font(.system(size: 13, design: .monospaced))
                .foregroundColor(MdSettingsStyle.secondary)
                .lineLimit(1)
                .frame(maxWidth: 110, alignment: .trailing)
                .help(value)
        }
    }

    private func keyCaps(_ row: MdSettingsValues) -> some View {
        let keys = row["keys"] as? [String] ?? []
        return HStack(spacing: 4) {
            if keys.isEmpty { detail(row["empty"] as? String ?? "") }
            ForEach(keys.indices, id: \.self) { index in
                Text(keys[index])
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(MdSettingsStyle.text)
                    .padding(.horizontal, 6)
                    .frame(minWidth: 23, minHeight: 22)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(MdSettingsStyle.keyBorder, lineWidth: 1))
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private func select(_ row: MdSettingsValues, id: String, disabled: Bool) -> some View {
        let options = row["options"] as? [String] ?? []
        let selected = row["index"] as? Int ?? -1
        let title = row["title"] as? String ?? ""
        if let width = row["segmentWidth"] as? Int {
            let subtitles = row["subtitles"] as? [String] ?? []
            let disabledOptions = row["disabledOptions"] as? [Int] ?? []
            let height = CGFloat((row["segmentHeight"] as? Int ?? 32) - 6)
            HStack(spacing: 0) {
                ForEach(options.indices, id: \.self) { index in
                    let active = index == selected
                    Button { send(id, index) } label: {
                        VStack(spacing: 0) {
                            Text(options[index])
                                .font(.system(size: 12, weight: active ? .semibold : .regular))
                                .foregroundColor(active ? .white : MdSettingsStyle.secondary)
                            if subtitles.indices.contains(index) {
                                Text(subtitles[index])
                                    .font(.system(size: 10))
                                    .foregroundColor(active ? .white.opacity(0.82) : MdSettingsStyle.muted)
                            }
                        }
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                        .frame(maxWidth: .infinity, minHeight: height)
                        .background(RoundedRectangle(cornerRadius: 8).fill(active ? MdSettingsStyle.accent : Color.clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainButtonStyle())
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .disabled(disabledOptions.contains(index))
                    .opacity(disabledOptions.contains(index) ? 0.55 : 1)
                }
            }
            .padding(3)
            .frame(maxWidth: CGFloat(width))
            .background(RoundedRectangle(cornerRadius: 10).fill(MdSettingsStyle.fill))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(title))
            .opacity(disabled ? 0.55 : 1)
            .disabled(disabled)
        } else {
            Menu {
                ForEach(options.indices, id: \.self) { index in
                    Button { send(id, index) } label: {
                        if index == selected {
                            Label(options[index], systemImage: "checkmark")
                        } else {
                            Text(options[index])
                        }
                    }
                }
            } label: {
                Text(options.indices.contains(selected) ? options[selected] : "—")
                    .font(.system(size: 13))
                    .foregroundColor(MdSettingsStyle.text)
                    .lineLimit(1)
                    .padding(.vertical, tab == "general" ? 0 : 5)
                    .frame(minHeight: tab == "general" ? 30 : nil)
            }
            .menuStyle(BorderlessButtonMenuStyle())
            .padding(.horizontal, 7)
            .frame(minWidth: id == "appearance" ? 94 : nil)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(MdSettingsStyle.canvas)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(MdSettingsStyle.border, lineWidth: 1)
                .allowsHitTesting(false))
            .accessibilityLabel(Text(title))
            .disabled(disabled)
        }
    }

    private func actionButtons(_ row: MdSettingsValues, locked: Bool, footer: Bool = false) -> some View {
        let buttons = row["buttons"] as? [MdSettingsValues] ?? []
        return HStack(spacing: 8) {
            ForEach(buttons.indices, id: \.self) { index in
                if footer && buttons[index]["primary"] as? Bool == true {
                    Spacer(minLength: 0)
                }
                action(buttons[index], locked: locked)
            }
        }
    }

    private func action(_ control: MdSettingsValues, locked: Bool = false, link: Bool = false) -> some View {
        let id = control["id"] as? String ?? ""
        let primary = control["primary"] as? Bool == true
        let link = link || control["link"] as? Bool == true
        return Button { send(id, ["fields": tab == "network" ? model.fields : [:]]) } label: {
            HStack(spacing: 5) {
                Text(control["label"] as? String ?? "")
                if link { Image(systemName: "arrow.up.right").font(.system(size: 9)) }
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(link ? MdSettingsStyle.link : primary ? .white : MdSettingsStyle.text)
            .padding(.horizontal, link ? 0 : 14)
            .frame(minHeight: 26)
            .background(Capsule().fill(link ? Color.clear : primary ? MdSettingsStyle.accent : MdSettingsStyle.fill))
            .contentShape(Rectangle())
        }
        .buttonStyle(MdSettingsButtonStyle())
        .disabled(locked || control["enabled"] as? Bool == false || id.isEmpty)
    }
}

@available(macOS 11, *)
private struct MdSettingsTextField: NSViewRepresentable {
    let text: Binding<String>
    let label: String
    let placeholder: String
    let secure: Bool
    let enabled: Bool

    func makeNSView(context: Context) -> NSTextField {
        let field = secure ? NSSecureTextField() : NSTextField()
        field.delegate = context.coordinator
        field.isEditable = true
        field.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        field.isBordered = false
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.focusRingType = .exterior
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.text = text
        field.setAccessibilityLabel(label)
        field.placeholderString = placeholder
        if field.isEnabled != enabled {
            if !enabled && field.currentEditor() != nil { field.window?.makeFirstResponder(nil) }
            field.isEnabled = enabled
        }
        let editor = field.currentEditor() as? NSTextView
        let value = text.wrappedValue
        guard field.stringValue != value, editor?.hasMarkedText() != true else { return }
        let selection = editor?.selectedRange()
        field.stringValue = value
        if let editor, let selection {
            editor.string = value
            if NSMaxRange(selection) <= (value as NSString).length { editor.setSelectedRange(selection) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: text) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            text.wrappedValue = field.stringValue
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            controlTextDidChange(notification)
        }
    }
}

@available(macOS 11, *)
private struct MdSettingsButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.52)
    }
}

@available(macOS 11, *)
private struct MdSettingsSwitchStyle: ToggleStyle {
    let title: String
    let knob: Color

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            Capsule().fill(configuration.isOn ? MdSettingsStyle.accent : MdSettingsStyle.off)
                .frame(width: 48, height: 28)
                .overlay(
                    Circle().fill(knob)
                        .frame(width: 22, height: 22)
                        .padding(3)
                        .shadow(color: .black.opacity(0.10), radius: 1, y: 1),
                    alignment: configuration.isOn ? .trailing : .leading
                )
        }
        .buttonStyle(MdSettingsButtonStyle())
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}
