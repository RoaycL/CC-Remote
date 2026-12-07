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
