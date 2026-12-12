import SwiftUI

private struct MdPortForwardDevice {
    let id: String
    let name: String
    let online: Bool
    let selectable: Bool

    init?(_ values: [String: Any]) {
        guard let id = values["id"] as? String, !id.isEmpty,
              let online = values["online"] as? Bool else { return nil }
        let name = values["name"] as? String ?? ""
        self.id = id
        self.name = name.isEmpty ? id : name
        self.online = online
        selectable = online && values["selectable"] as? Bool == true
    }
}

private struct MdPortForwardRule {
    struct ID: Hashable {
        let peerId: String
        let localPort: Int
    }

    let id: ID
    let name: String
    let peerName: String
    let localAddress: String
    let remoteHost: String
    let remotePort: Int
    let canOpenSession: Bool

    init?(_ values: [String: Any]) {
        guard let peerId = values["peerId"] as? String, !peerId.isEmpty,
              let localPort = values["localPort"] as? Int, (1...65535).contains(localPort),
              let remotePort = values["remotePort"] as? Int, (1...65535).contains(remotePort),
              let localAddress = values["localAddress"] as? String, !localAddress.isEmpty,
              let remoteHost = values["remoteHost"] as? String else { return nil }
        let peerName = values["peerName"] as? String ?? ""
        id = ID(peerId: peerId, localPort: localPort)
        name = values["name"] as? String ?? ""
        self.peerName = peerName.isEmpty ? peerId : peerName
        self.localAddress = localAddress
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        canOpenSession = values["canOpenSession"] as? Bool == true
    }

    var remoteAddress: String {
        let host = remoteHost.contains(":") && !remoteHost.hasPrefix("[") ? "[\(remoteHost)]" : remoteHost
        if host.isEmpty || host == "127.0.0.1" || host == "localhost" { return "\(peerName):\(remotePort)" }
        return "\(peerName) · \(host):\(remotePort)"
    }

    var actionFields: [String: Any] { ["peerId": id.peerId, "localPort": id.localPort] }
}

private struct MdPortForwardDraft {
    let id: Int
    var peerId: String
    var localPort: String
    var remotePort: String
    var name: String

    init?(_ values: [String: Any]) {
        guard let id = values["id"] as? Int else { return nil }
        self.id = id
        peerId = values["peerId"] as? String ?? ""
        localPort = values["localPort"] as? String ?? ""
        remotePort = values["remotePort"] as? String ?? ""
        name = values["name"] as? String ?? ""
    }

    var normalizedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func port(_ input: String) -> Int? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 5, text.utf8.allSatisfy({ (48...57).contains($0) }), let port = Int(text),
              (1...65535).contains(port) else { return nil }
        return port
    }
}

private struct MdPortForwardSnapshot {
    let revision: Int
    let devices: [MdPortForwardDevice]
    let rules: [MdPortForwardRule]
    let form: MdPortForwardDraft?
    let busy: Bool
    let error: String?
    let notice: String?
    let labels: [String: String]

    init?(_ values: [String: Any]) {
        guard let revision = values["revision"] as? Int,
              let devices = values["devices"] as? [[String: Any]],
              let rules = values["rules"] as? [[String: Any]] else { return nil }
        self.revision = revision
        self.devices = devices.compactMap(MdPortForwardDevice.init)
        self.rules = rules.compactMap(MdPortForwardRule.init)
        form = (values["form"] as? [String: Any]).flatMap(MdPortForwardDraft.init)
        busy = values["busy"] as? Bool == true
        error = values["error"] as? String
        notice = values["notice"] as? String
        labels = values["labels"] as? [String: String] ?? [:]
    }
}

@available(macOS 11, *)
private struct MdSwiftPortForwardView: View {
    @ObservedObject var page: MdSwiftPageState
    let send: (Int, String, [String: Any]) -> Void
    @State private var editedDraft: MdPortForwardDraft?

    private var language: MdDeviceGridLanguage {
        MdDeviceGridLanguage(page.values["deviceGridTitle"] as? String ?? "")
    }

    var body: some View {
        GeometryReader { geometry in
            if let snapshot = MdPortForwardSnapshot(page.values) {
                let inset: CGFloat = geometry.size.width < 760 ? 24 : 40
                let width = max(0, geometry.size.width - inset * 2)
                ScrollView {
                    content(snapshot, width: width)
                        .padding(.horizontal, inset)
                        .padding(.top, 12)
                        .padding(.bottom, 24)
                }
            } else {
                ProgressView(language.text("正在加载映射", "正在載入對映", "Loading mappings"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(MdPortForwardColor.canvas))
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func content(_ snapshot: MdPortForwardSnapshot, width: CGFloat) -> some View {
        if let form = snapshot.form, width >= 1000 {
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 18) {
                    header(snapshot, width: width - 380)
                    list(snapshot, width: width - 380)
                }
                formView(form, snapshot: snapshot).frame(width: 360)
            }
        } else {
            VStack(alignment: .leading, spacing: 18) {
                header(snapshot, width: width)
                if let form = snapshot.form { formView(form, snapshot: snapshot) }
                list(snapshot, width: width)
            }
        }
    }

    private func header(_ snapshot: MdPortForwardSnapshot, width: CGFloat) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(language.text("端口映射", "埠對映", "Port forwarding"))
                    .font(.system(size: 24, weight: .bold))
                    .foregroundColor(Color(MdPortForwardColor.ink))
                    .accessibilityAddTraits(.isHeader)
                if width < 760 { summary(snapshot) }
            }
            if width >= 760 { summary(snapshot) }
            Spacer(minLength: 0)
            Button(action: { send(snapshot.revision, "refresh", [:]) }) {
                Image(systemName: "arrow.clockwise").font(.system(size: 14)).frame(width: 28, height: 32)
            }
            .buttonStyle(PlainButtonStyle())
            .foregroundColor(Color(MdPortForwardColor.secondary))
            .accessibilityLabel(Text(language.text("刷新映射", "重新整理對映", "Refresh mappings")))
            .help(language.text("刷新映射", "重新整理對映", "Refresh mappings"))
            .disabled(snapshot.busy)
            Button(action: { send(snapshot.revision, "new", [:]) }) {
                HStack(spacing: 6) {
                    Image(systemName: "plus").accessibilityHidden(true)
                    Text(language.text("新建映射", "新增對映", "New mapping"))
                }.fixedSize()
            }
            .buttonStyle(MdPortForwardButtonStyle(height: 38, primary: true))
            .disabled(snapshot.busy || snapshot.form != nil)
        }
        .frame(minHeight: 38)
    }

    private func summary(_ snapshot: MdPortForwardSnapshot) -> some View {
        let fallback = language.text("把远程电脑上的服务接到本机端口", "把遠端電腦上的服務接到本機連接埠",
                                     "Reach a service on a remote computer through a local port.")
        return Text(snapshot.labels["description"] ?? fallback)
            .font(.system(size: 14)).foregroundColor(Color(MdPortForwardColor.secondary))
    }

    private func list(_ snapshot: MdPortForwardSnapshot, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                if snapshot.rules.isEmpty {
                    Text(language.text("暂无已保存的映射", "尚無已儲存的對映", "No saved mappings"))
                        .font(.system(size: 14)).foregroundColor(Color(MdPortForwardColor.secondary))
                        .frame(maxWidth: .infinity, minHeight: 64)
                }
                ForEach(snapshot.rules, id: \.id) { rule in
                    if rule.id != snapshot.rules.first?.id {
                        Rectangle().fill(Color(MdPortForwardColor.separator)).frame(height: 1)
                    }
                    MdSwiftPortForwardRow(rule: rule, language: language, compact: width < 750) { id in
                        send(snapshot.revision, id, rule.actionFields)
                    }
                    .disabled(snapshot.busy)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 3)
            .background(MdPortForwardColor.cardBackground)

            if snapshot.form == nil, let error = snapshot.error, !error.isEmpty {
                Text(error).font(.system(size: 13)).foregroundColor(.red)
            }
            if let notice = snapshot.notice, !notice.isEmpty {
                Text(notice).font(.system(size: 13)).foregroundColor(Color(MdPortForwardColor.secondary))
            }
            if !snapshot.rules.isEmpty, let hint = snapshot.labels["hint"] {
                Text(hint).font(.system(size: 13)).foregroundColor(Color(MdPortForwardColor.secondary))
            }
        }
    }

    private func formView(_ form: MdPortForwardDraft, snapshot: MdPortForwardSnapshot) -> some View {
        let draft = Binding<MdPortForwardDraft>(get: {
            if let edited = editedDraft, edited.id == form.id { return edited }
            return form
        }, set: { editedDraft = $0 })
        return MdSwiftPortForwardForm(draft: draft, devices: snapshot.devices, language: language, error: snapshot.error,
                                      busy: snapshot.busy, noDevicesText: snapshot.labels["noDevices"]) { id, fields in
            send(snapshot.revision, id, fields)
        }
    }
}

@available(macOS 11, *)
private struct MdSwiftPortForwardRow: View {
    let rule: MdPortForwardRule
    let language: MdDeviceGridLanguage
    let compact: Bool
    let send: (String) -> Void

    var body: some View {
        Group {
            if compact {
                VStack(alignment: .leading, spacing: 8) {
                    identity
                    endpoints
                    actions
                }
                .padding(.vertical, 10)
            } else {
                HStack(spacing: 14) {
                    identity.frame(maxWidth: .infinity, alignment: .leading)
                    endpoints.frame(width: 315)
                    actions
                }
                .frame(minHeight: 62)
            }
        }
    }

    private var identity: some View {
        HStack(spacing: 14) {
            Image(systemName: "desktopcomputer").font(.system(size: 15, weight: .medium))
                .foregroundColor(.white).frame(width: 44, height: 30)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(MdPalette.rgb(0x2B5F8A))))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(rule.name.isEmpty ? rule.peerName : rule.name)
                    .font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    .foregroundColor(Color(MdPortForwardColor.ink))
                Text(language.text("TCP · 已保存", "TCP · 已儲存", "TCP · Saved"))
                    .font(.system(size: 13)).foregroundColor(Color(MdPortForwardColor.secondary))
            }
        }
    }

    private var endpoints: some View {
        HStack(spacing: 9) {
            endpoint(rule.remoteAddress)
            Image(systemName: "arrow.right").font(.system(size: 11, weight: .semibold))
                .foregroundColor(Color(MdPortForwardColor.secondary)).accessibilityHidden(true)
            endpoint(rule.localAddress, local: true)
        }
    }

    private func endpoint(_ address: String, local: Bool = false) -> some View {
        Text(address).font(.system(size: 13, design: .monospaced)).lineLimit(1).truncationMode(.middle)
            .foregroundColor(Color(local ? MdPortForwardColor.greenText : MdPortForwardColor.ink)).padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 29, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(local ? MdPortForwardColor.greenWash : MdPortForwardColor.canvas)))
            .help(address)
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Button(language.text("复制地址", "複製位址", "Copy address")) { send("copy") }
                .buttonStyle(MdPortForwardButtonStyle())
            Button(language.text("打开会话", "開啟工作階段", "Open session")) { send("openSession") }
                .buttonStyle(MdPortForwardButtonStyle()).disabled(!rule.canOpenSession)
            Button(action: { send("delete") }) {
                Image(systemName: "trash").font(.system(size: 13)).frame(width: 28, height: 34)
            }
            .buttonStyle(PlainButtonStyle()).foregroundColor(Color(MdPortForwardColor.secondary))
            .accessibilityLabel(Text(language.text("删除映射", "刪除對映", "Delete mapping")))
            .help(language.text("删除映射", "刪除對映", "Delete mapping"))
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

@available(macOS 11, *)
private struct MdSwiftPortForwardForm: View {
    @Binding var draft: MdPortForwardDraft
    let devices: [MdPortForwardDevice]
    let language: MdDeviceGridLanguage
    let error: String?
    let busy: Bool
    let noDevicesText: String?
    let send: (String, [String: Any]) -> Void

    private var selectedDevice: MdPortForwardDevice? { devices.first { $0.id == draft.peerId } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(language.text("新建端口映射", "新增埠對映", "New port mapping"))
                .font(.system(size: 18, weight: .bold)).foregroundColor(Color(MdPortForwardColor.ink))
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 5) {
                let label = language.text("远程设备", "遠端裝置", "Remote device")
                fieldLabel(label)
                devicePicker(label)
            }
            HStack(spacing: 10) {
                field(language.text("远程端口", "遠端連接埠", "Remote port"), $draft.remotePort, port: true)
                field(language.text("本机端口", "本機連接埠", "Local port"), $draft.localPort, port: true)
            }
            field(language.text("名称（可不填）", "名稱（選填）", "Name (optional)"), $draft.name)
            VStack(alignment: .leading, spacing: 5) {
                fieldLabel(language.text("协议", "通訊協定", "Protocol"))
                HStack(spacing: 0) {
                    segment("TCP", selected: true).accessibilityAddTraits(.isSelected)
                    segment(language.text("UDP 暂不可用", "UDP 暫無法使用", "UDP unavailable"), selected: false, available: false)
                }
                .padding(3).background(RoundedRectangle(cornerRadius: 10).fill(Color(MdPortForwardColor.canvas)))
            }
            preview
            if let message = validationError ?? error, !message.isEmpty {
                Text(message).font(.system(size: 13)).foregroundColor(.red)
            }
            HStack(spacing: 10) {
                if busy { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
                Button(language.text("取消", "取消", "Cancel")) { send("cancel", [:]) }
                    .buttonStyle(MdPortForwardButtonStyle(height: 40))
                Button(language.text("创建", "建立", "Create"), action: create)
                    .buttonStyle(MdPortForwardButtonStyle(height: 40, primary: true))
                    .disabled(selectedDevice?.selectable != true || MdPortForwardDraft.port(draft.localPort) == nil ||
                              MdPortForwardDraft.port(draft.remotePort) == nil || validationError != nil)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MdPortForwardColor.cardBackground)
        .disabled(busy)
    }

    @ViewBuilder
    private func devicePicker(_ label: String) -> some View {
        if devices.isEmpty {
            fieldLabel(noDevicesText ?? language.text("没有可用的远程设备", "沒有可用的遠端裝置", "No remote devices available"))
                .frame(minHeight: 40, alignment: .leading)
        } else if devices.count <= 2 {
            HStack(spacing: 0) {
                ForEach(devices, id: \.id) { device in
                    Button(action: { draft.peerId = device.id }) {
                        segment(device.name, selected: device.id == draft.peerId, available: device.selectable)
                    }
                    .buttonStyle(PlainButtonStyle()).disabled(!device.selectable)
                    .accessibilityAddTraits(device.id == draft.peerId ? .isSelected : [])
                    .accessibilityLabel(Text(deviceLabel(device)))
                    .help(deviceLabel(device))
                }
            }
            .padding(3).background(RoundedRectangle(cornerRadius: 10).fill(Color(MdPortForwardColor.canvas)))
            .accessibilityElement(children: .contain).accessibilityLabel(Text(label))
        } else {
            mdDeviceGridMenu(Menu {
                ForEach(devices, id: \.id) { device in
                    Button(deviceLabel(device)) { draft.peerId = device.id }.disabled(!device.selectable)
                }
            } label: {
                HStack {
                    Text(selectedDevice?.name ?? language.text("选择设备", "選擇裝置", "Choose a device"))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.up.chevron.down").accessibilityHidden(true)
                }
                .font(.system(size: 13)).foregroundColor(Color(MdPortForwardColor.ink))
                .padding(.horizontal, 12).frame(height: 40)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(MdPortForwardColor.canvas)))
            }).accessibilityLabel(Text(label))
        }
    }

    private func deviceLabel(_ device: MdPortForwardDevice) -> String {
        if !device.online { return "\(device.name) · \(language.text("离线", "離線", "Offline"))" }
        if !device.selectable { return "\(device.name) · \(language.text("不可用", "無法使用", "Unavailable"))" }
        return device.name
    }

    private func segment(_ label: String, selected: Bool, available: Bool = true) -> some View {
        Text(label).font(.system(size: 13, weight: selected ? .semibold : .regular)).lineLimit(1)
            .foregroundColor(Color(selected && available ? MdPortForwardColor.ink : MdPortForwardColor.secondary))
            .opacity(available ? 1 : 0.7)
            .padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 34)
            .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color(MdPortForwardColor.surface) : .clear)
                .shadow(color: .black.opacity(selected ? 0.12 : 0), radius: 1, y: 1))
    }

    private func fieldLabel(_ label: String) -> some View {
        Text(label).font(.system(size: 13)).foregroundColor(Color(MdPortForwardColor.secondary))
    }

    private func field(_ label: String, _ value: Binding<String>, port: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            fieldLabel(label).accessibilityHidden(true)
            TextField(port ? "1–65535" : "", text: value).textFieldStyle(PlainTextFieldStyle())
                .font(.system(size: 15, design: port ? .monospaced : .default))
                .foregroundColor(Color(MdPortForwardColor.ink)).accessibilityLabel(Text(label))
                .padding(.horizontal, 13).frame(height: 42)
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(MdPortForwardColor.fieldBorder))
                    .allowsHitTesting(false))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var preview: some View {
        let local = MdPortForwardDraft.port(draft.localPort).map { "127.0.0.1:\($0)" } ?? "127.0.0.1:—"
        let remote = MdPortForwardDraft.port(draft.remotePort).map(String.init) ?? "—"
        let peer = selectedDevice?.name ?? language.text("所选设备", "所選裝置", "Selected device")
        return Text("\(local)  →  \(peer):\(remote)").font(.system(size: 13))
            .foregroundColor(Color(MdPortForwardColor.greenText))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14).padding(.vertical, 12).frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(MdPortForwardColor.greenWash)))
    }

    private var validationError: String? {
        if [draft.localPort, draft.remotePort].contains(where: { !$0.isEmpty && MdPortForwardDraft.port($0) == nil }) {
            return language.text("请输入 1–65535 之间的端口。", "請輸入介於 1–65535 的連接埠。", "Enter a port from 1 to 65535.")
        }
        if draft.normalizedName.unicodeScalars.count > 64 {
            return language.text("名称最长 64 个字符。", "名稱最多 64 個字元。", "Use 64 characters or fewer for the name.")
        }
        return nil
    }

    private func create() {
        guard let device = selectedDevice, device.selectable, validationError == nil,
              let local = MdPortForwardDraft.port(draft.localPort),
              let remote = MdPortForwardDraft.port(draft.remotePort) else { return }
        send("create", ["peerId": device.id, "localPort": String(local), "remotePort": String(remote),
                        "name": draft.normalizedName, "protocol": "tcp"])
    }
}

@available(macOS 11, *)
private enum MdPortForwardColor {
    static let canvas = MdPalette.color(0xF3F4F1, 0x141816)
    static let surface = MdPalette.color(0xFFFFFF, 0x1D2220)
    static let fieldBorder = MdPalette.color(0xDADDD7, 0x343B37)
    static let cardBorder = MdPalette.color(0xE2E5E0, 0x2C3330)
    static let separator = MdPalette.color(0xE2E5E0, 0x262C29)
    static let ink = MdPalette.color(0x1C2320, 0xE9EDEA)
    static let secondary = MdPalette.color(0x5C6660, 0xA7B0AB)
    static let disabled = MdPalette.color(0xB5BBB5, 0x7A847E)
    static let green = MdPalette.color(0x16825D, 0x2FA678)
    static let greenWash = MdPalette.color(0xDDF0E7, 0x173A2C)
    static let greenText = MdPalette.color(0x0E5F43, 0x6FD3A6)
    static let disabledPrimaryText = MdPalette.color(0x5C6660, 0x7A847E)
    static let disabledPrimaryFill = MdPalette.color(0xE6E8E3, 0x2A302D)

    static var cardBackground: some View {
        RoundedRectangle(cornerRadius: 16).fill(Color(surface))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color(cardBorder)))
    }
}

@available(macOS 11, *)
private struct MdPortForwardButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    var height: CGFloat = 34
    var primary = false

    func makeBody(configuration: Configuration) -> some View {
        let foreground = primary
            ? (enabled ? .white : Color(MdPortForwardColor.disabledPrimaryText))
            : Color(enabled ? MdPortForwardColor.ink : MdPortForwardColor.disabled)
        let background = primary
            ? (enabled ? MdPortForwardColor.green : MdPortForwardColor.disabledPrimaryFill)
            : MdPortForwardColor.canvas
        return configuration.label
            .font(.system(size: primary ? 14 : 13, weight: primary ? .bold : .regular))
            .padding(.horizontal, primary ? 18 : 12)
            .frame(height: height)
            .foregroundColor(foreground)
            .background(Capsule().fill(Color(background)))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}
