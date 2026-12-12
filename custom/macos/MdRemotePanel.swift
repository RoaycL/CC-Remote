import Cocoa
import CoreText
import SwiftUI

@available(macOS 11, *)
final class MdRemotePanel: NSObject, NSPopoverDelegate {
    enum Presentation {
        case standard
        case quality(QualityStatus)
        case compact(width: CGFloat)
        case controlCenter
        case connectionInfo
    }

    struct QualityStatus: Equatable {
        struct Metric: Equatable {
            let label: String
            let value: String
        }

        let metrics: [Metric]
        let summary: String?

        init(delay: String?, delayLabel: String?, summary: String?) {
            if let delay = delay, let delayLabel = delayLabel {
                metrics = [.init(label: delayLabel, value: delay)]
            } else {
                metrics = []
            }
            self.summary = summary
        }

        init(_ state: [String: Any]) {
            metrics = (state["metrics"] as? [[String: Any]] ?? []).compactMap { metric in
                guard let label = metric["label"] as? String,
                      let value = metric["value"] as? String, !value.isEmpty else { return nil }
                return Metric(label: label, value: value)
            }
            summary = state["summary"] as? String
        }
    }

    let token: String?
    private let popover = NSPopover()
    private let model = Model()
    private let isConnectionInfo: Bool
    private var sessionCard: MdRemoteSessionCard?
    private var done: ((Int?) -> Void)?
    private var selection: Int?

    init(_ state: [String: Any], presentation: Presentation = .standard,
         done: @escaping (Int?) -> Void) {
        token = state["panelToken"] as? String
        self.done = done
        if case .connectionInfo = presentation { isConnectionInfo = true }
        else { isConnectionInfo = false }
        super.init()
        if case .quality = presentation { model.sectionedQuality = state["layout"] as? String == "quality" }
        update(state)
        popover.behavior = .transient
        popover.delegate = self
        let choose: (Int?) -> Void = { [weak self] id in
            self?.selection = id
            self?.close()
        }
        switch presentation {
        case .standard:
            popover.contentViewController = NSHostingController(rootView: Body(
                model: model, closeLabel: state["close"] as? String ?? "", choose: choose
            ))
            let height = min(470, max(124, model.rows.reduce(56) { $0 + $1.height }))
            popover.contentSize = NSSize(width: 340, height: CGFloat(height))
        case let .quality(status):
            if model.sectionedQuality {
                sessionCard = MdRemoteSessionCard(
                    content: NSHostingView(rootView: FullscreenQualityBody(model: model, choose: choose)),
                    size: NSSize(width: 380, height: 306), rightAligned: false, castsShadow: true,
                    toolbarTrailingInset: 60
                ) { choose(nil) }
            } else {
                updateQualityStatus(status)
                popover.contentViewController = NSHostingController(rootView: QualityBody(model: model, choose: choose))
                let details = model.qualityDetails.reduce(0) { $0 + $1.height + 3 }
                popover.contentSize = NSSize(width: 380, height: CGFloat(min(470, 192 + details)))
            }
        case let .compact(width):
            popover.contentViewController = NSHostingController(rootView: CompactBody(model: model, choose: choose))
            let height = min(470, model.rows.reduce(16) { $0 + $1.compactHeight })
            popover.contentSize = NSSize(width: width, height: CGFloat(height))
        case .controlCenter:
            sessionCard = MdRemoteSessionCard(
                content: NSHostingView(rootView: ControlCenterBody(state: state, choose: choose)),
                size: NSSize(width: 600, height: 607.84), rightAligned: false, castsShadow: true
            ) { choose(nil) }
        case .connectionInfo:
            sessionCard = MdRemoteSessionCard(
                content: NSHostingView(rootView: ConnectionInfoBody(model: model, choose: choose)),
                size: NSSize(width: 380, height: 490), rightAligned: true
            ) { choose(nil) }
        }
    }

    func update(_ state: [String: Any]) {
        if isConnectionInfo {
            let info = ConnectionInfo(state)
            if model.connectionInfo != info { model.connectionInfo = info }
            return
        }
        if model.sectionedQuality {
            if state["metrics"] != nil || state["summary"] != nil {
                let status = QualityStatus(state)
                if model.qualityStatus != status { model.qualityStatus = status }
            }
            if state["items"] == nil, state["title"] == nil { return }
        }
        let title = state["title"] as? String ?? ""
        let rows = Row.decode(state["items"])
        if model.title != title { model.title = title }
        if model.rows != rows { model.rows = rows }
    }

    func show(below anchor: NSView) {
        popover.show(relativeTo: anchor.bounds, of: anchor,
                     preferredEdge: anchor.isFlipped ? .maxY : .minY)
        if !popover.isShown { finish(nil) }
    }

    func show(above anchor: NSView, relativeTo rect: NSRect) {
        popover.show(relativeTo: rect, of: anchor,
                     preferredEdge: anchor.isFlipped ? .minY : .maxY)
        if !popover.isShown { finish(nil) }
    }

    var isSessionCard: Bool { sessionCard != nil }

    func showSessionCard(in root: NSView, anchor: NSView, toolbarInset: CGFloat?) {
        guard let sessionCard = sessionCard,
              sessionCard.show(in: root, anchor: anchor, toolbarInset: toolbarInset)
        else { finish(nil); return }
    }

    func updateQualityStatus(_ status: QualityStatus) {
        if !model.sectionedQuality, model.qualityStatus != status { model.qualityStatus = status }
    }

    func close() {
        if let sessionCard = sessionCard {
            sessionCard.removeFromSuperview()
            finish(selection ?? -1)
        } else if popover.isShown { popover.close() }
        else { finish(-1) }
    }

    func popoverDidClose(_ notification: Notification) { finish(selection ?? -1) }

    private func finish(_ answer: Int?) {
        let reply = done
        done = nil
        reply?(answer)
    }

    private final class Model: ObservableObject {
        @Published var title = ""
        @Published var rows: [Row] = []
        @Published var qualityStatus: QualityStatus?
        @Published var connectionInfo = ConnectionInfo([:])
        var sectionedQuality = false

        var qualityPresets: [Row] {
            if sectionedQuality { return rows.first?.children ?? [] }
            // The quality section sends its presets before custom quality and other settings.
            return Array(rows.prefix { $0.type == "item" && $0.subtitle == nil && $0.hint == nil })
        }

        var qualityDetails: ArraySlice<Row> {
            sectionedQuality ? [] : rows.dropFirst(qualityPresets.count)
        }
    }

    private struct Row: Identifiable, Equatable {
        let id: Int
        let action: Int?
        let type: String
        let label: String
        let hint: String?
        let subtitle: String?
        let checked: Bool
        let children: [Row]

        static func decode(_ value: Any?) -> [Row] {
            ((value as? [[String: Any]]) ?? []).enumerated().map { index, item in
                Row(id: index, action: item["enabled"] as? Bool == true ? item["id"] as? Int : nil,
                    type: item["t"] as? String ?? "", label: item["label"] as? String ?? "",
                    hint: item["hint"] as? String, subtitle: item["subtitle"] as? String,
                    checked: item["checked"] as? Bool == true, children: decode(item["children"]))
            }
        }

        var height: Int {
            switch type {
            case "sep": return 9
            case "sub": return 26 + children.reduce(0) { $0 + $1.height }
            default: return subtitle == nil ? 26 : 48
            }
        }

        var compactHeight: Int {
            type == "item" && subtitle == nil ? 36 : height
        }
    }

    private struct ControlCenterBody: View {
        private struct Group: Identifiable {
            let id: String
            let title: String
            let rows: [Row]

            static func decode(_ value: Any?) -> [Group] {
                (value as? [[String: Any]] ?? []).compactMap { group in
                    guard let id = group["id"] as? String, let title = group["title"] as? String else { return nil }
                    let rows = Row.decode(group["items"])
                    return rows.isEmpty ? nil : Group(id: id, title: title, rows: rows)
                }
            }
        }

        private let title: String
        private let context: String
        private let leading: [Group]
        private let trailing: [Group]
        private let overflow: Row?
        private let choose: (Int?) -> Void

        init(state: [String: Any], choose: @escaping (Int?) -> Void) {
            title = state["title"] as? String ?? ""
            context = state["context"] as? String ?? ""
            leading = Group.decode(state["left"])
            trailing = Group.decode(state["right"])
            overflow = (state["overflow"] as? [String: Any]).flatMap { Row.decode([$0]).first }
            self.choose = choose
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Text(verbatim: title)
                        .font(MdRemoteControlFont.sans(15, bold: true))
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    if let overflow = overflow, let action = overflow.action {
                        Button { choose(action) } label: {
                            Text(verbatim: overflow.label)
                                .font(MdRemoteControlFont.sans(12, bold: true))
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .frame(height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    Text(verbatim: context)
                        .font(MdRemoteControlFont.sans(12))
                        .foregroundColor(SessionColors.controlCenterSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(context)
                }
                .frame(height: 18)
                GeometryReader { geometry in
                    ScrollView {
                        if geometry.size.width >= 520 {
                            let width = (geometry.size.width - 12) / 2
                            HStack(alignment: .top, spacing: 12) {
                                column(leading, width: width)
                                column(trailing, width: width)
                            }
                        } else {
                            column(leading + trailing, width: geometry.size.width)
                        }
                    }
                }
            }
            .padding(16)
            .foregroundColor(SessionColors.ink)
            .background(Color(MdPalette.surface))
        }

        private func column(_ groups: [Group], width: CGFloat) -> some View {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: group.title)
                            .font(MdRemoteControlFont.sans(12, bold: true))
                            .foregroundColor(SessionColors.controlCenterSecondary)
                            .frame(height: 14)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(group.rows) { row in
                            ControlCenterRow(row: row, choose: choose,
                                segmentWidth: min(group.id == "display" ? 150 : 170, max(0, width - 28 - 10 - 60)))
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 12).fill(SessionColors.well))
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private struct ControlCenterRow: View {
        let row: Row
        let choose: (Int?) -> Void
        let segmentWidth: CGFloat

        var body: some View {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: row.label)
                        .font(MdRemoteControlFont.sans(13))
                        .frame(minHeight: 16)
                    if let subtitle = row.subtitle {
                        Text(verbatim: subtitle)
                            .font(MdRemoteControlFont.sans(11))
                            .foregroundColor(SessionColors.controlCenterSecondary)
                            .frame(minHeight: 13)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                control
            }
            .padding(.vertical, 7)
        }

        @ViewBuilder private var control: some View {
            switch row.type {
            case "toggle":
                Toggle(isOn: Binding(get: { row.checked }, set: { _ in select(row) })) {
                    Text(verbatim: row.label)
                }
                .toggleStyle(SessionSwitchStyle(label: row.label))
                .disabled(row.action == nil)
                .opacity(row.action == nil ? 0.55 : 1)
            case "relayAction":
                Button { select(row) } label: { SessionSwitchImage(isOn: false) }
                    .buttonStyle(PlainButtonStyle())
                    .disabled(row.action == nil)
                    .opacity(row.action == nil ? 0.55 : 1)
                    .accessibilityLabel(Text(verbatim: row.label))
                    .accessibilityHint(Text(verbatim: row.subtitle ?? ""))
            case "segments":
                HStack(spacing: 0) {
                    ForEach(row.children) { option in
                        Button { select(option) } label: {
                            Text(verbatim: option.label)
                                .font(MdRemoteControlFont.sans(12, bold: option.checked))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                                .padding(.horizontal, 3)
                                .frame(maxWidth: .infinity)
                                .frame(height: option.label == "1:1" ? 26 : 24)
                                .foregroundColor(option.checked ? .white : SessionColors.controlCenterUnselected)
                                .background(RoundedRectangle(cornerRadius: 6)
                                    .fill(option.checked ? SessionColors.green : Color.clear))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                        .disabled(option.action == nil)
                        .opacity(option.action == nil ? 0.55 : 1)
                        .help(option.label)
                        .accessibilityAddTraits(option.checked ? .isSelected : [])
                    }
                }
                .padding(2)
                .frame(width: segmentWidth)
                .background(RoundedRectangle(cornerRadius: 8).fill(SessionColors.pill))
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text(verbatim: row.label))
            case "menu":
                Menu {
                    ForEach(row.children) { item in
                        ControlMenuItem(row: item, choose: choose)
                    }
                } label: {
                    Text(verbatim: row.hint ?? row.label)
                        .font(MdRemoteControlFont.sans(12, bold: true))
                        .lineLimit(1)
                }
                .menuStyle(BorderlessButtonMenuStyle())
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(Capsule().fill(SessionColors.pill))
                .fixedSize()
                .help(row.label)
                .accessibilityLabel(Text(verbatim: row.label))
            case "value":
                Text(verbatim: row.hint ?? "-")
                    .font(MdRemoteControlFont.sans(12))
                    .foregroundColor(SessionColors.controlCenterSecondary)
            default:
                SessionPillButton(label: row.hint ?? row.label, action: row.action, choose: choose,
                                  font: MdRemoteControlFont.sans(12, bold: true))
                    .help(row.label)
                    .accessibilityLabel(Text(verbatim: row.label))
            }
        }

        private func select(_ option: Row) {
            if let action = option.action { choose(action) }
        }
    }

    private struct ControlMenuItem: View {
        let row: Row
        let choose: (Int?) -> Void

        var body: some View {
            switch row.type {
            case "sep":
                Divider()
            case "sub":
                Menu {
                    ForEach(row.children) { item in
                        ControlMenuItem(row: item, choose: choose)
                    }
                } label: {
                    Text(verbatim: row.label)
                }
            default:
                Button {
                    if let action = row.action { choose(action) }
                } label: {
                    if row.checked {
                        Label { Text(verbatim: row.label) } icon: { Image(systemName: "checkmark") }
                    } else {
                        Text(verbatim: row.label)
                    }
                }
                .disabled(row.action == nil)
            }
        }
    }

    private struct SessionSwitchStyle: ToggleStyle {
        let label: String

        func makeBody(configuration: Configuration) -> some View {
            Button {
                configuration.isOn.toggle()
            } label: {
                SessionSwitchImage(isOn: configuration.isOn)
            }
            .buttonStyle(PlainButtonStyle())
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityValue(configuration.isOn ? Text("On") : Text("Off"))
        }
    }

    private struct SessionSwitchImage: View {
        let isOn: Bool

        var body: some View {
            Capsule()
                .fill(isOn ? SessionColors.green : SessionColors.switchOff)
                .frame(width: 39.36, height: 22.96)
                .overlay(Circle()
                    .fill(Color.white)
                    .frame(width: 18.04, height: 18.04)
                    .shadow(color: .black.opacity(0.16), radius: 1, y: 1)
                    .offset(x: isOn ? 8.2 : -8.2))
        }
    }

    private struct SessionPillButton: View {
        let label: String
        let action: Int?
        let choose: (Int?) -> Void
        var font: Font = .system(size: 12, weight: .semibold)

        var body: some View {
            Button {
                if let action = action { choose(action) }
            } label: {
                Text(verbatim: label)
                    .font(font)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(Capsule().fill(SessionColors.pill))
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(action == nil)
            .opacity(action == nil ? 0.55 : 1)
        }
    }

    private struct ConnectionInfo: Equatable {
        struct Security: Equatable, Identifiable {
            let id: String
            let label: String
            let value: String
            let on: Bool?
        }

        let title: String
        let transport: String
        let trusted: Bool?
        let latency: [Row]
        let details: [Row]
        let securityTitle: String
        let security: [Security]
        let fingerprintLabel: String
        let fingerprint: String
        let copy: Row?

        init(_ state: [String: Any]) {
            let items = Row.decode(state["items"])
            let legacyRows = items.filter { $0.type == "value" }
            title = state["title"] as? String ?? ""
            transport = state["transport"] as? String ?? legacyRows.dropFirst(4).first?.hint ?? ""
            trusted = state["trusted"] as? Bool
            latency = state["latency"] == nil ? Array(legacyRows.prefix(3)) : Row.decode(state["latency"])
            // The existing info snapshot starts with latency, elapsed time, transport and encryption.
            details = state["details"] == nil ? Array(legacyRows.dropFirst(5)) : Row.decode(state["details"])
            securityTitle = state["securityTitle"] as? String ?? ""
            security = (state["security"] as? [[String: Any]] ?? []).compactMap { row in
                guard let id = row["id"] as? String, let label = row["label"] as? String,
                      let value = row["value"] as? String else { return nil }
                return Security(id: id, label: label, value: value, on: row["on"] as? Bool)
            }
            fingerprintLabel = state["fingerprintLabel"] as? String ?? ""
            fingerprint = state["fingerprint"] as? String ?? ""
            copy = items.first { $0.type == "item" }
        }
    }

    private struct ConnectionInfoBody: View {
        @ObservedObject var model: Model
        let choose: (Int?) -> Void

        private var info: ConnectionInfo { model.connectionInfo }

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "shield")
                        .font(.system(size: 14))
                        .foregroundColor(statusColor(info.trusted))
                        .accessibilityHidden(true)
                    Text(verbatim: info.title)
                        .font(.system(size: 15, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    if !info.transport.isEmpty { badge(info.transport, on: info.trusted) }
                }
                HStack(spacing: 6) {
                    ForEach(info.latency) { metric in
                        VStack(spacing: 2) {
                            Text(verbatim: metric.hint ?? "-")
                                .font(.system(size: 15, weight: .semibold).monospacedDigit())
                            Text(verbatim: metric.label)
                                .font(.system(size: 11))
                                .foregroundColor(SessionColors.secondary)
                        }
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity)
                        .frame(height: 55)
                        .background(RoundedRectangle(cornerRadius: 10).fill(SessionColors.well))
                        .accessibilityElement(children: .combine)
                    }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        details
                        if !info.security.isEmpty { security }
                    }
                }
                HStack(spacing: 12) {
                    if !info.fingerprintLabel.isEmpty {
                        Text(verbatim: "\(info.fingerprintLabel) \(info.fingerprint.isEmpty ? "-" : info.fingerprint)")
                            .font(.system(size: 11))
                            .foregroundColor(SessionColors.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(info.fingerprint)
                    }
                    Spacer(minLength: 0)
                    if let copy = info.copy {
                        SessionPillButton(label: copy.label, action: copy.action, choose: choose)
                            .fixedSize()
                    }
                }
            }
            .padding(16)
            .foregroundColor(SessionColors.ink)
            .background(Color(MdPalette.surface))
        }

        private var details: some View {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(info.details) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(verbatim: row.label).foregroundColor(SessionColors.secondary)
                        Spacer(minLength: 0)
                        Text(verbatim: row.hint ?? "-")
                            .font(.system(size: 12).monospacedDigit())
                            .multilineTextAlignment(.trailing)
                    }
                    .font(.system(size: 12))
                    .padding(.vertical, 4)
                    .frame(minHeight: 28)
                    .accessibilityElement(children: .combine)
                    if row.id != info.details.last?.id {
                        Rectangle().fill(SessionColors.line).frame(height: 1)
                    }
                }
            }
        }

        private var security: some View {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: info.securityTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(SessionColors.secondary)
                    .accessibilityAddTraits(.isHeader)
                ForEach(info.security) { row in
                    HStack(spacing: 8) {
                        Image(systemName: row.on == true ? "checkmark" :
                            row.on == false ? "exclamationmark.triangle" : "minus")
                            .font(.system(size: 11))
                            .foregroundColor(statusColor(row.on))
                            .frame(width: 14)
                            .accessibilityHidden(true)
                        Text(verbatim: row.label).font(.system(size: 13))
                        Spacer(minLength: 0)
                        badge(row.value, on: row.on)
                    }
                    .frame(minHeight: 32)
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 10).fill(SessionColors.well))
        }

        private func badge(_ label: String, on: Bool?) -> some View {
            Text(verbatim: label).font(.system(size: 12, weight: .semibold))
                .foregroundColor(statusColor(on))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6).fill(
                    on == true ? SessionColors.greenWash : on == false ? SessionColors.amberWash : SessionColors.well
                ))
        }

        private func statusColor(_ on: Bool?) -> Color {
            on == true ? SessionColors.greenInk : on == false ? SessionColors.amber : SessionColors.secondary
        }
    }

    private enum SessionColors {
        static let ink = Color(MdPalette.color(0x1C2320, 0xF5F7F5))
        static let secondary = Color(MdPalette.color(0x606B64, 0xC4CCC7))
        static let controlCenterSecondary = Color(MdPalette.color(0x8A938D, 0xC4CCC7))
        static let controlCenterUnselected = Color(MdPalette.color(0x5C6660, 0xF5F7F5))
        static let well = Color(MdPalette.color(0xF3F4F1, 0x323733))
        static let pill = Color(MdPalette.color(0xE6E8E3, 0x414742))
        static let line = Color(MdPalette.color(0xEEF0EC, 0x414742))
        static let switchOff = Color(MdPalette.color(0xC4C9C2, 0x646F68))
        static let green = Color(MdPalette.rgb(0x16825D))
        static let greenInk = Color(MdPalette.color(0x0E5F43, 0xA9E9CC))
        static let greenWash = Color(MdPalette.color(0xDDF0E7, 0x294438))
        static let amber = Color(MdPalette.color(0x8A5100, 0xF7C57A))
        static let amberWash = Color(MdPalette.color(0xFBF0DC, 0x533F24))
    }

    private struct Body: View {
        @ObservedObject var model: Model
        let closeLabel: String
        let choose: (Int?) -> Void

        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(model.title).font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Button(closeLabel) { choose(nil) }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                }
                Divider()
                ScrollView {
                    Rows(rows: model.rows, choose: choose)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private struct QualityBody: View {
        @ObservedObject var model: Model
        let choose: (Int?) -> Void
        private let ink = Color(MdPalette.color(0x1C2320, 0xF5F7F5))
        private let secondary = Color(MdPalette.color(0x5C6660, 0xC4CCC7))
        private let well = Color(MdPalette.color(0xF3F4F1, 0x343936))

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: model.title)
                    .font(.system(size: 14, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                if !model.qualityPresets.isEmpty { segments(model.qualityPresets) }
                if !model.qualityDetails.isEmpty {
                    ScrollView {
                        Rows(rows: Array(model.qualityDetails), choose: choose)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if let metrics = model.qualityStatus?.metrics, !metrics.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(metrics, id: \.label) { metric in
                            VStack(spacing: 0) {
                                Text(verbatim: metric.value).font(.system(size: 17, weight: .semibold))
                                Text(verbatim: metric.label).font(.system(size: 12)).foregroundColor(secondary)
                            }
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity)
                            .frame(height: 53)
                            .background(RoundedRectangle(cornerRadius: 10).fill(well))
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                if let summary = model.qualityStatus?.summary, !summary.isEmpty {
                    Text(verbatim: summary).font(.system(size: 12))
                        .foregroundColor(secondary).lineLimit(1)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .foregroundColor(ink)
            .background(Color(MdPalette.surface))
        }

        private func segments(_ rows: [Row]) -> some View {
            HStack(spacing: 0) {
                ForEach(rows) { row in
                    Button {
                        if let id = row.action { choose(id) }
                    } label: {
                        Text(verbatim: row.label)
                            .font(.system(size: 14, weight: row.checked ? .bold : .regular))
                            .foregroundColor(row.checked ? .white : secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                            .background(RoundedRectangle(cornerRadius: 8)
                                .fill(row.checked ? Color(MdPalette.rgb(0x16825D)) : Color.clear))
                            .contentShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(PlainButtonStyle())
                    .disabled(row.action == nil)
                    .accessibilityAddTraits(row.checked ? .isSelected : [])
                }
            }
            .padding(3)
            .background(RoundedRectangle(cornerRadius: 10).fill(well))
        }
    }

    private struct FullscreenQualityBody: View {
        @ObservedObject var model: Model
        let choose: (Int?) -> Void
        private let ink = Color(MdPalette.color(0x1C2320, 0xE9EDEA))
        private let secondary = Color(MdPalette.color(0x5C6660, 0xA7B0AB))
        private let muted = Color(MdPalette.color(0x8A938D, 0x7A847E))
        private let well = Color(MdPalette.color(0xF3F4F1, 0x141816))
        private let accent = Color(MdPalette.color(0x16825D, 0x2FA678))

        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    heading(model.title)
                    if let quality = model.rows.first {
                        segments(quality.children, height: 41)
                        Text(verbatim: quality.subtitle ?? "").font(.system(size: 12))
                            .foregroundColor(muted).lineLimit(1).minimumScaleFactor(0.8)
                            .frame(height: 14)
                            .help(quality.hint ?? "")
                    }
                    if let frameRate = model.rows.dropFirst().first {
                        HStack {
                            heading(frameRate.label)
                            Spacer(minLength: 0)
                            if let hint = frameRate.hint {
                                Text(verbatim: hint).font(.system(size: 12)).foregroundColor(secondary)
                            }
                        }
                        segments(frameRate.children, height: 32)
                    }
                    if let status = model.qualityStatus {
                        HStack(spacing: 8) {
                            ForEach(status.metrics, id: \.label) { metric in
                                VStack(spacing: 0) {
                                    Text(verbatim: metric.value).font(.system(size: 17, weight: .semibold))
                                    Text(verbatim: metric.label).font(.system(size: 12)).foregroundColor(secondary)
                                }
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity)
                                .frame(height: 53)
                                .background(RoundedRectangle(cornerRadius: 10).fill(well))
                                .accessibilityElement(children: .combine)
                            }
                        }
                        if let summary = status.summary {
                            Text(verbatim: summary).font(.system(size: 12))
                                .foregroundColor(secondary).lineLimit(1)
                                .frame(height: 16)
                        }
                    }
                }
                .padding(16)
            }
            .foregroundColor(ink)
            .background(Color(MdPalette.color(0xFFFFFF, 0x1D2220)))
            .onExitCommand { choose(nil) }
        }

        private func heading(_ text: String) -> some View {
            Text(verbatim: text).font(.system(size: 14, weight: .bold))
                .frame(height: 17)
                .accessibilityAddTraits(.isHeader)
        }

        private func segments(_ rows: [Row], height: CGFloat) -> some View {
            HStack(spacing: 0) {
                ForEach(rows) { row in
                    let labelColor = row.action == nil ? muted : secondary
                    Button {
                        if let id = row.action { choose(id) }
                    } label: {
                        VStack(spacing: 0) {
                            Text(verbatim: row.label)
                                .font(.system(size: 14, weight: row.checked ? .bold : .regular))
                                .foregroundColor(row.checked ? .white : labelColor)
                            if let subtitle = row.subtitle {
                                Text(verbatim: subtitle).font(.system(size: 10.5))
                                    .foregroundColor(row.checked ? .white.opacity(0.8) : muted)
                            }
                        }
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity)
                        .frame(height: height)
                        .background(RoundedRectangle(cornerRadius: 8).fill(row.checked ? accent : .clear))
                        .contentShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(PlainButtonStyle())
                    .disabled(row.action == nil)
                    .accessibilityAddTraits(row.checked ? .isSelected : [])
                    .accessibilityHint(Text(verbatim: row.hint ?? ""))
                    .help(row.hint ?? row.label)
                }
            }
            .padding(3)
            .background(RoundedRectangle(cornerRadius: 10).fill(well))
        }
    }

    private struct CompactBody: View {
        @ObservedObject var model: Model
        let choose: (Int?) -> Void

        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(model.rows) { row in
                        if row.type == "item", row.subtitle == nil {
                            CompactItem(row: row, choose: choose)
                        } else {
                            RowBody(row: row, choose: choose).padding(.horizontal, 12)
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundColor(Color(MdPalette.color(0x1C2320, 0xE9EDEA)))
            .background(Color(MdPalette.color(0xFFFFFF, 0x1D2220)))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: model.title))
        }
    }

    private struct CompactItem: View {
        let row: Row
        let choose: (Int?) -> Void
        @State private var hovered = false

        var body: some View {
            Button {
                if let action = row.action { choose(action) }
            } label: {
                HStack(spacing: 8) {
                    Text(verbatim: row.label).lineLimit(1)
                    Spacer(minLength: 0)
                    if let hint = row.hint {
                        Text(verbatim: hint)
                            .foregroundColor(Color(MdPalette.color(0x606266, 0xA7B0AB)))
                    }
                    if row.checked {
                        Image(systemName: "checkmark")
                            .foregroundColor(Color(MdPalette.color(0x16825D, 0x4CC38A)))
                            .accessibilityHidden(true)
                    }
                }
                .font(.system(size: 14))
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(RoundedRectangle(cornerRadius: 8)
                    .fill(hovered && row.action != nil
                          ? Color(MdPalette.color(0xDDF0E7, 0x173A2C)) : Color.clear))
                .contentShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(row.action == nil)
            .onHover { hovered = $0 }
            .help(row.label)
            .accessibilityAddTraits(row.checked ? .isSelected : [])
        }
    }

    private struct Rows: View {
        let rows: [Row]
        let choose: (Int?) -> Void

        var body: some View {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(rows) { row in
                    RowBody(row: row, choose: choose).equatable()
                }
            }
            .font(.system(size: 12))
        }
    }

    private struct RowBody: View, Equatable {
        let row: Row
        let choose: (Int?) -> Void

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.row == rhs.row }

        @ViewBuilder var body: some View {
            switch row.type {
            case "sep":
                Divider().padding(.vertical, 3)
            case "header":
                Text(row.label).font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Color(MdPalette.secondary))
            case "sub":
                DisclosureGroup(row.label) {
                    Rows(rows: row.children, choose: choose)
                }
                .padding(.vertical, 3)
            case "value":
                HStack(alignment: .firstTextBaseline) {
                    Text(row.label).foregroundColor(Color(MdPalette.secondary))
                    Spacer(minLength: 12)
                    Text(row.hint ?? "").multilineTextAlignment(.trailing)
                }
                .padding(.vertical, 2)
            default:
                if let id = row.action {
                    Button(action: { choose(id) }) { item(row) }
                } else {
                    item(row).foregroundColor(Color(row.checked ? MdPalette.text : MdPalette.secondary))
                }
            }
        }

        private func item(_ row: Row) -> some View {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if row.checked { Image(systemName: "checkmark").foregroundColor(Color(MdPalette.accentText)) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.label)
                    if let subtitle = row.subtitle {
                        Text(subtitle).font(.system(size: 11)).foregroundColor(Color(MdPalette.secondary))
                    }
                }
                Spacer(minLength: 0)
                if let hint = row.hint { Text(hint).foregroundColor(Color(MdPalette.secondary)) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

@available(macOS 11, *)
private enum MdRemoteControlFont {
    private static let regular = load("ControlCenterSans-Regular")
    private static let bold = load("ControlCenterSans-Bold")

    static func sans(_ size: CGFloat, bold: Bool = false) -> Font {
        guard let font = bold ? Self.bold : regular else {
            return .system(size: size, weight: bold ? .bold : .regular)
        }
        return Font(CTFontCreateWithGraphicsFont(font, size, nil, nil))
    }

    private static func load(_ name: String) -> CGFont? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "ttf", subdirectory: "IdentityFonts"),
              let data = CGDataProvider(url: url as CFURL) else { return nil }
        return CGFont(data)
    }
}

@available(macOS 11, *)
private final class MdRemoteSessionCard: NSView {
    private let content: NSView
    private let cardShadow: CALayer?
    private let size: NSSize
    private let rightAligned: Bool
    private let toolbarTrailingInset: CGFloat?
    private let dismiss: () -> Void
    private weak var anchor: NSView?
    private var toolbarInset: CGFloat?

    init(content: NSView, size: NSSize, rightAligned: Bool, castsShadow: Bool = false,
         toolbarTrailingInset: CGFloat? = nil,
         dismiss: @escaping () -> Void) {
        self.content = content
        cardShadow = castsShadow ? CALayer() : nil
        self.size = size
        self.rightAligned = rightAligned
        self.toolbarTrailingInset = toolbarTrailingInset
        self.dismiss = dismiss
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        if let shadow = cardShadow {
            wantsLayer = true
            layer?.masksToBounds = false
            shadow.shadowColor = NSColor(srgbRed: 0.08, green: 0.12, blue: 0.10, alpha: 1).cgColor
            shadow.shadowOpacity = 0.25
            shadow.shadowRadius = 18
            shadow.shadowOffset = CGSize(width: 0, height: -12)
            layer?.insertSublayer(shadow, at: 0)
        }
        content.wantsLayer = true
        content.layer?.cornerRadius = 16
        content.layer?.masksToBounds = true
        addSubview(content)
    }

    required init?(coder: NSCoder) { return nil }

    func show(in root: NSView, anchor: NSView, toolbarInset: CGFloat?) -> Bool {
        guard let window = root.window, anchor.window === window,
              root.bounds.width > 40, root.bounds.height > 0 else { return false }
        self.anchor = anchor
        self.toolbarInset = toolbarInset
        frame = root.bounds
        root.addSubview(self, positioned: .above, relativeTo: nil)
        needsLayout = true
        layoutSubtreeIfNeeded()
        window.makeFirstResponder(self)
        return true
    }

    override var acceptsFirstResponder: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let anchor = anchor else { return }
        let margin: CGFloat = 20
        let anchorBounds = toolbarInset.map { anchor.bounds.insetBy(dx: $0, dy: $0) } ?? anchor.bounds
        let reference = convert(anchorBounds, from: anchor)
        let width = min(size.width, max(0, bounds.width - 2 * margin))
        let x: CGFloat
        if let inset = toolbarTrailingInset, toolbarInset != nil {
            x = max(bounds.minX + margin, reference.maxX - inset - width)
        } else if rightAligned {
            x = bounds.maxX - margin - width
        } else {
            let center = toolbarInset == nil ? reference.midX : bounds.midX
            x = min(max(bounds.minX + margin, center - width / 2), bounds.maxX - margin - width)
        }
        let bottom = toolbarInset == nil ? bounds.minY + margin
            : reference.maxY + (toolbarTrailingInset == nil ? 8 : 20)
        let top = toolbarInset == nil ? reference.minY - 8 : bounds.maxY - margin
        let height = min(size.height, max(0, top - bottom))
        let y = toolbarInset == nil ? top - height : bottom
        content.frame = NSRect(x: x, y: y, width: width, height: height)
        if let shadow = cardShadow {
            shadow.frame = content.frame
            shadow.shadowPath = CGPath(roundedRect: shadow.bounds, cornerWidth: 16, cornerHeight: 16, transform: nil)
        }
    }

    override func mouseDown(with event: NSEvent) { dismissOutside(event) }

    override func rightMouseDown(with event: NSEvent) { dismissOutside(event) }

    private func dismissOutside(_ event: NSEvent) {
        if !content.frame.contains(convert(event.locationInWindow, from: nil)) { dismiss() }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { dismiss() }
        else { super.keyDown(with: event) }
    }

    override func cancelOperation(_ sender: Any?) { dismiss() }
}

@available(macOS 11, *)
final class MdRemoteSessionDialog: NSView {
    enum Kind: String {
        case locked
        case paused
        case disconnected
        case exit
        case keyboardLayout
    }

    let id: String
    let sessionID: String
    private let cancel: Int?
    private var reply: (([String: Any]) -> Void)?

    init(id: String, sessionID: String, kind: Kind, args: [String: Any], state: [String: Any],
         reply: @escaping ([String: Any]) -> Void) {
        self.id = id
        self.sessionID = sessionID
        cancel = args["cancel"] as? Int
        self.reply = reply
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        let host = NSHostingView(rootView: Card(kind: kind, args: args, state: state) { [weak self] in
            self?.finish($0, text: $1, checked: $2)
        })
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    required init?(coder: NSCoder) { return nil }

    override var acceptsFirstResponder: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        if let cancel = cancel { finish(cancel) }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancelOperation(nil) }
        else { super.keyDown(with: event) }
    }

    func dismiss() { finish(-1) }

    private func finish(_ button: Int, text: String = "", checked: Bool = false) {
        guard let reply = reply else { return }
        self.reply = nil
        removeFromSuperview()
        reply(["button": button, "text": text, "checked": checked])
    }

    private struct Card: View {
        let kind: Kind
        let args: [String: Any]
        let state: [String: Any]
        let reply: (Int, String, Bool) -> Void
        @State private var password = ""
        @State private var checked = false
        @State private var iso: Bool

        private let surface = Color(MdPalette.color(0xFFFFFF, 0x242429))
        private let ink = Color(MdPalette.color(0x1C2320, 0xFFFFFF))
        private let secondary = Color(MdPalette.color(0x5C6660, 0xAFB8B2))
        private let muted = Color(MdPalette.color(0x707B73, 0xAFB8B2))
        private let accent = Color(MdPalette.color(0x16825D, 0x16825D))
        private let accentWash = Color(MdPalette.color(0xDDF0E7, 0x294A3D))
        private let neutral = Color(MdPalette.color(0xE6E8E3, 0x454749))
        private let inset = Color(MdPalette.color(0xF3F4F1, 0x303235))
        private let border = Color(MdPalette.color(0xE6E8E3, 0x46484A))
        private let danger = Color(MdPalette.color(0xC2412D, 0xC2412D))
        private let dangerWash = Color(MdPalette.color(0xFBE4DF, 0x542F2C))

        private var buttons: [String] { args["buttons"] as? [String] ?? [] }
        private var cancel: Int? { args["cancel"] as? Int }
        private var width: CGFloat {
            switch kind {
            case .paused: return 360
            case .keyboardLayout: return 460
            default: return 400
            }
        }

        init(kind: Kind, args: [String: Any], state: [String: Any],
             reply: @escaping (Int, String, Bool) -> Void) {
            self.kind = kind
            self.args = args
            self.state = state
            self.reply = reply
            _iso = State(initialValue: state["current"] as? String == "ISO")
        }

        var body: some View {
            GeometryReader { metrics in
                ZStack {
                    Color(MdPalette.rgb(0x1C2320, kind == .paused ? 0.55 : 0.45))
                    ScrollView {
                        content
                            .padding(24)
                            .frame(width: min(width, max(1, metrics.size.width - 32)))
                            .background(RoundedRectangle(cornerRadius: 18).fill(surface))
                            .shadow(color: .black.opacity(0.16), radius: 18, y: 8)
                            .padding(.vertical, 16)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: metrics.size.height)
                    }
                }
            }
            .edgesIgnoringSafeArea(.all)
        }

        @ViewBuilder private var content: some View {
            switch kind {
            case .locked: locked
            case .paused: paused
            case .disconnected: disconnected
            case .exit: exit
            case .keyboardLayout: keyboardLayout
            }
        }

        private var exit: some View {
            VStack(alignment: .leading, spacing: 14) {
                heading
                HStack(spacing: 8) {
                    if let label = args["checkbox"] as? String {
                        Toggle(isOn: $checked) {
                            Text(verbatim: label).font(.system(size: 13)).foregroundColor(secondary)
                        }
                        .toggleStyle(CheckboxToggleStyle())
                    }
                    Spacer(minLength: 0)
                    pill(1, fill: neutral, text: ink) { complete(1) }
                        .keyboardShortcut(.cancelAction)
                    pill(0, fill: danger, text: .white) { complete(0, checked: checked) }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }

        private var keyboardLayout: some View {
            VStack(alignment: .leading, spacing: 14) {
                heading
                if let options = state["options"] as? [[String: String]], options.count == 2 {
                    HStack(spacing: 12) {
                        keyboardChoice(options[0], isISO: false)
                        keyboardChoice(options[1], isISO: true)
                    }
                    HStack {
                        Spacer()
                        pill(0, fill: accent, text: .white) { complete(0, text: iso ? "ISO" : "Not ISO") }
                            .keyboardShortcut(.defaultAction)
                    }
                }
            }
        }

        private func keyboardChoice(_ option: [String: String], isISO: Bool) -> some View {
            let selected = iso == isISO
            return Button { iso = isISO } label: {
                VStack(alignment: .leading, spacing: 6) {
                    VStack(spacing: 4) {
                        GeometryReader { proxy in
                            HStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(accent.opacity(0.8))
                                    .frame(width: proxy.size.width * (isISO ? 0.19 : 0.45))
                                RoundedRectangle(cornerRadius: 3).fill(neutral)
                            }
                        }
                        .frame(height: 16)
                        RoundedRectangle(cornerRadius: 3).fill(neutral).frame(height: 16)
                    }
                    .padding(7)
                    .background(RoundedRectangle(cornerRadius: 6).fill(surface))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(border))
                    .accessibilityHidden(true)
                    Text(verbatim: option["title"] ?? "")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(ink)
                    Text(verbatim: option["detail"] ?? "")
                        .font(.system(size: 11))
                        .foregroundColor(muted)
                }
                .padding(15)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12).fill(selected ? accentWash : inset))
                .overlay(RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(selected ? accent : border, lineWidth: selected ? 1.5 : 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            .accessibilityAddTraits(selected ? .isSelected : [])
        }

        private var paused: some View {
            VStack(spacing: 12) {
                badge("pause", ink: accent, fill: accentWash)
                heading.multilineTextAlignment(.center).padding(.horizontal, 6)
                pill(0, fill: accent, text: .white) { complete(0) }
                    .keyboardShortcut(.defaultAction)
            }
            .frame(maxWidth: .infinity)
        }

        private var disconnected: some View {
            VStack(alignment: .leading, spacing: 14) {
                badge("link", ink: danger, fill: dangerWash)
                heading
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    if buttons.count > 1 {
                        pill(0, fill: neutral, text: ink) { complete(0) }
                        let countdown = args["countdown"] as? [String: Any]
                        Button { complete(1) } label: {
                            pillLabel(fill: accent, text: .white) {
                                CountdownLabel(label: buttons[1],
                                               seconds: countdown?["seconds"] as? Int ?? 0,
                                               suffix: countdown?["suffix"] as? String ?? "")
                            }
                        }
                        .buttonStyle(PlainButtonStyle())
                        .keyboardShortcut(.defaultAction)
                    } else {
                        pill(0, fill: accent, text: .white) { complete(0) }
                            .keyboardShortcut(.defaultAction)
                    }
                }
            }
        }

        private struct CountdownLabel: View {
            let label: String
            let suffix: String
            let deadline: Date
            @State private var remaining: Int

            init(label: String, seconds: Int, suffix: String) {
                self.label = label
                self.suffix = suffix
                deadline = Date().addingTimeInterval(Double(seconds))
                _remaining = State(initialValue: seconds)
            }

            var body: some View {
                if remaining > 0 {
                    Text(verbatim: label + suffix.replacingOccurrences(of: "{0}", with: String(remaining)))
                        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { now in
                            remaining = max(0, Int(ceil(deadline.timeIntervalSince(now))))
                        }
                } else {
                    Text(verbatim: label)
                }
            }
        }

        private var locked: some View {
            VStack(alignment: .leading, spacing: 14) {
                badge("lock", ink: accent, fill: accentWash)
                heading
                if let input = args["input"] as? [String: Any],
                   let placeholder = input["placeholder"] as? String {
                    MdRemotePasswordField(text: $password, placeholder: placeholder, secure: true,
                                          submit: submitPassword, cancel: cancelPassword)
                        .padding(.horizontal, 13)
                        .frame(height: 41)
                        .background(RoundedRectangle(cornerRadius: 10).fill(inset))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(border))
                }
                if let touchId = state["touchId"] as? String {
                    Button { complete(2) } label: {
                        Label { Text(verbatim: touchId) } icon: { Image(systemName: "touchid") }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(accent)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
                if let error = state["error"] as? String {
                    Text(verbatim: error).font(.system(size: 12)).foregroundColor(danger)
                }
                if let note = state["note"] as? String {
                    Text(verbatim: note)
                        .font(.system(size: 12))
                        .foregroundColor(muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    pill(1, fill: neutral, text: ink, action: cancelPassword)
                        .keyboardShortcut(.cancelAction)
                    pill(0, fill: accent, text: .white, action: submitPassword)
                        .keyboardShortcut(.defaultAction)
                        .disabled(password.isEmpty)
                        .opacity(password.isEmpty ? 0.5 : 1)
                }
            }
        }

        private var heading: some View {
            VStack(alignment: kind == .paused ? .center : .leading, spacing: kind == .paused ? 12 : 6) {
                Text(verbatim: args["title"] as? String ?? "")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(ink)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: args["message"] as? String ?? "")
                    .font(.system(size: 13))
                    .foregroundColor(secondary)
                    .lineSpacing(3)
            }
            .fixedSize(horizontal: false, vertical: true)
        }

        private func badge(_ symbol: String, ink: Color, fill: Color) -> some View {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .medium))
                .foregroundColor(ink)
                .frame(width: 44, height: 44)
                .background(Circle().fill(fill))
                .accessibilityHidden(true)
        }

        private func pill(_ index: Int, fill: Color, text: Color, action: @escaping () -> Void) -> some View {
            Button(action: action) {
                pillLabel(fill: fill, text: text) {
                    Text(verbatim: buttons.indices.contains(index) ? buttons[index] : "")
                }
            }
            .buttonStyle(PlainButtonStyle())
        }

        private func pillLabel<Label: View>(fill: Color, text: Color, @ViewBuilder label: () -> Label) -> some View {
            label()
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(text)
                .padding(.horizontal, 18)
                .frame(minHeight: 34)
                .background(Capsule().fill(fill))
        }

        private func submitPassword() {
            if !password.isEmpty { complete(0, text: password) }
        }

        private func cancelPassword() { complete(cancel ?? -1) }

        private func complete(_ button: Int, text: String = "", checked: Bool = false) {
            password = ""
            reply(button, text, checked)
        }
    }
}

/// UU Mac title bar shield → 安全状态: a popover of live switches that stays
/// open while they change (each change goes back through `act`).
@available(macOS 11, *)
final class MdSecurityPanel: NSObject, NSPopoverDelegate {
    private let popover = NSPopover()
    private let model = Model()
    private var done: (() -> Void)?
    private let hosting: NSHostingController<Body>

    init(_ state: [String: Any], act: @escaping (String, Any) -> Void, done: @escaping () -> Void) {
        self.done = done
        hosting = NSHostingController(rootView: Body(model: model, act: act))
        super.init()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = hosting
        update(state)
    }

    func update(_ state: [String: Any]) {
        let title = state["title"] as? String ?? ""
        let badge = state["badge"] as? String ?? ""
        let empty = state["empty"] as? String ?? ""
        let rows = Row.decode(state["rows"])
        if model.title != title { model.title = title }
        if model.badge != badge { model.badge = badge }
        if model.empty != empty { model.empty = empty }
        if model.rows != rows { model.rows = rows }
        let size = hosting.sizeThatFits(in: NSSize(width: 300, height: 600))
        popover.contentSize = NSSize(width: 300, height: max(80, ceil(size.height)))
    }

    func show(below anchor: NSView) {
        popover.show(relativeTo: anchor.bounds, of: anchor,
                     preferredEdge: anchor.isFlipped ? .maxY : .minY)
        if !popover.isShown { finish() }
    }

    func close() {
        if popover.isShown { popover.close() } else { finish() }
    }

    func popoverDidClose(_ notification: Notification) { finish() }

    private func finish() {
        let reply = done
        done = nil
        reply?()
    }

    private final class Model: ObservableObject {
        @Published var title = ""
        @Published var badge = ""
        @Published var empty = ""
        @Published var rows: [Row] = []
    }

    struct Option: Equatable, Identifiable {
        let id: Int
        let label: String
        let checked: Bool
    }

    struct Row: Equatable, Identifiable {
        let id: String
        let type: String
        let symbol: String
        let label: String
        let subtitle: String
        let on: Bool
        let enabled: Bool
        let value: String
        let options: [Option]

        static func decode(_ value: Any?) -> [Row] {
            ((value as? [[String: Any]]) ?? []).compactMap { item in
                guard let id = item["id"] as? String else { return nil }
                let options = ((item["options"] as? [[String: Any]]) ?? []).compactMap { option -> Option? in
                    guard let id = option["id"] as? Int else { return nil }
                    return Option(id: id, label: option["label"] as? String ?? "",
                                  checked: option["checked"] as? Bool == true)
                }
                return Row(id: id, type: item["type"] as? String ?? "toggle",
                           symbol: item["symbol"] as? String ?? "shield",
                           label: item["label"] as? String ?? "",
                           subtitle: item["subtitle"] as? String ?? "",
                           on: item["on"] as? Bool == true,
                           enabled: item["enabled"] as? Bool ?? true,
                           value: item["value"] as? String ?? "", options: options)
            }
        }
    }

    private struct Body: View {
        @ObservedObject var model: Model
        let act: (String, Any) -> Void

        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text(model.title).font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Color(MdPalette.text))
                    Spacer(minLength: 8)
                    if !model.badge.isEmpty {
                        HStack(spacing: 3) {
                            Image(systemName: "checkmark.shield").font(.system(size: 10, weight: .medium))
                            Text(model.badge).font(.system(size: 11, weight: .medium))
                        }
                        .foregroundColor(Color(red: 0.13, green: 0.6, blue: 0.33))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color(red: 0.13, green: 0.6, blue: 0.33).opacity(0.13)))
                    }
                }
                .padding(.bottom, 10)
                if model.rows.isEmpty {
                    Divider()
                    Text(model.empty).font(.system(size: 12))
                        .foregroundColor(Color(MdPalette.secondary))
                        .padding(.vertical, 10)
                }
                ForEach(model.rows) { row in
                    Divider()
                    RowView(row: row, act: act)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 6)
            .frame(width: 300, alignment: .topLeading)
        }
    }

    private struct RowView: View {
        let row: Row
        let act: (String, Any) -> Void
        @State private var pending: Bool?

        var body: some View {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: row.symbol)
                    .font(.system(size: 13))
                    .foregroundColor(Color(MdPalette.text))
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.label).font(.system(size: 13)).foregroundColor(Color(MdPalette.text))
                    if !row.subtitle.isEmpty {
                        Text(row.subtitle).font(.system(size: 11))
                            .foregroundColor(Color(MdPalette.secondary))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                control
            }
            .padding(.vertical, 10)
            .onChange(of: row.on) { _ in pending = nil }
        }

        @ViewBuilder private var control: some View {
            if row.type == "choice" {
                Menu {
                    ForEach(row.options) { option in
                        Button {
                            act(row.id, option.id)
                        } label: {
                            if option.checked {
                                Label(option.label, systemImage: "checkmark")
                            } else {
                                Text(option.label)
                            }
                        }
                    }
                } label: {
                    Text(row.value).font(.system(size: 12))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(!row.enabled)
            } else {
                Toggle("", isOn: Binding(
                    get: { pending ?? row.on },
                    set: { value in
                        pending = value
                        act(row.id, value)
                    }))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(!row.enabled)
            }
        }
    }
}
