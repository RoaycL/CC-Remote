import Cocoa
import SwiftUI

@available(macOS 11, *)
final class MdRemotePanel: NSObject, NSPopoverDelegate {
    private let popover = NSPopover()
    private let model = Model()
    private var done: ((Int?) -> Void)?
    private var selection: Int?

    init(_ state: [String: Any], done: @escaping (Int?) -> Void) {
        self.done = done
        super.init()
        update(state)
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: Body(
            model: model, closeLabel: state["close"] as? String ?? "",
            choose: { [weak self] id in
                self?.selection = id
                self?.close()
            }
        ))
        let height = min(470, max(124, model.rows.reduce(56) { $0 + $1.height }))
        popover.contentSize = NSSize(width: 340, height: CGFloat(height))
    }

    func update(_ state: [String: Any]) {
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

    func close() {
        if popover.isShown { popover.close() }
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
