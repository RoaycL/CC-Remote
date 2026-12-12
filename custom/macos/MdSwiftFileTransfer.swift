import Cocoa
import Combine
import SwiftUI

enum MdTransferSide: CaseIterable, Equatable { case local, remote }
enum MdTransferNavigation: String { case path, back, parent, entry }

struct MdTransferRequest {
    let id: UUID
    let hidden: Bool
    let back: Bool
    let fallback: String?
}

struct MdTransferRow: Equatable {
    let name: String
    let type: Int
    let size: UInt64
    let modified: UInt64
    var directory: Bool { type <= 3 }

    init(_ entry: MdBridgeFileEntry) {
        name = entry.name
        type = Int(entry.entryType)
        size = entry.size
        modified = entry.modifiedTime
    }

    init?(_ entry: [String: Any]) {
        guard let name = entry["name"] as? String,
              let type = entry["entry_type"] as? NSNumber,
              let size = entry["size"] as? NSNumber,
              let modified = entry["modified_time"] as? NSNumber else { return nil }
        self.name = name
        self.type = type.intValue
        self.size = size.uint64Value
        self.modified = modified.uint64Value
    }
}

struct MdTransferJob: Identifiable, Equatable {
    let id: Int
    let download: Bool
    let name: String
    let status: String
    let size: String
    let source: String
    let destination: String
    let resume: Bool
    let cancel: Bool

    init?(_ row: [String: Any]) {
        guard let id = row["actionID"] as? Int else { return nil }
        self.id = id
        download = row["download"] as? Bool ?? false
        name = row["name"] as? String ?? ""
        status = row["status"] as? String ?? ""
        size = row["size"] as? String ?? ""
        source = row["source"] as? String ?? ""
        destination = row["destination"] as? String ?? ""
        resume = row["resume"] as? Bool ?? false
        cancel = row["cancel"] as? Bool ?? false
    }
}

struct MdTransferPane {
    var home = ""
    var path = ""
    var history: [String] = []
    var hidden = false
    var pending: MdTransferRequest?
    var rows: [MdTransferRow] = []
    var selection: Set<String> = []
    var error = ""
}

@available(macOS 11, *)
final class MdFileTransferViewModel: ObservableObject {
    let localName: String
    private let labels: [String: String]
    let locale: Locale?
    @Published var remoteName: String
    @Published var connection: String
    @Published var allowed = false
    @Published var windows = false
    @Published var sending = false
    @Published var local = MdTransferPane()
    @Published var remote = MdTransferPane()
    @Published var selectedSide: MdTransferSide?
    @Published var conflictSide: MdTransferSide?
    @Published var jobs: [MdTransferJob] = []

    init(_ args: [String: Any]) {
        labels = args["labels"] as? [String: String] ?? [:]
        locale = (args["locale"] as? String).map { Locale(identifier: $0) }
        localName = args["localName"] as? String ?? ""
        remoteName = args["remoteName"] as? String ?? ""
        connection = labels["connecting"] ?? ""
    }

    func label(_ key: String) -> String { labels[key] ?? key }

    func label(_ key: String, fallback: String) -> String { labels[key] ?? fallback }

    subscript(_ side: MdTransferSide) -> MdTransferPane {
        get { side == .local ? local : remote }
        set {
            if side == .local { local = newValue } else { remote = newValue }
        }
    }

    var canDrop: Bool {
        allowed && !sending && remote.pending == nil && !remote.path.isEmpty &&
            !(windows && remote.path == "/") && conflictSide == nil
    }

    func canSend(_ side: MdTransferSide) -> Bool {
        allowed && !sending && local.pending == nil && remote.pending == nil &&
            !local.path.isEmpty && !remote.path.isEmpty && !(windows && remote.path == "/") &&
            self[side].rows.contains { $0.type != 3 && self[side].selection.contains($0.name) }
    }
}

enum MdTransferAction {
    case browse(MdTransferSide, String), back(MdTransferSide), parent(MdTransferSide)
    case open(MdTransferSide, String), hidden(MdTransferSide, Bool)
    case select(MdTransferSide, Set<String>), send(MdTransferSide), job(MdTransferJob)
    case drop([String])
}

@available(macOS 11, *)
struct MdSwiftFileTransfer: View {
    @ObservedObject var model: MdFileTransferViewModel
    let send: (MdTransferAction) -> Void
    private let background = Color(MdPalette.color(0xEDEDED, 0x242429))
    private let border = Color(NSColor(md: 0xE5E5E5))

    var body: some View {
        VStack(spacing: 26) {
            VStack(spacing: 10) {
                HStack {
                    machine(model.localName, "local", alignment: .leading)
                    direction(.local, symbol: "arrow.right")
                    direction(.remote, symbol: "arrow.left")
                    machine(model.remoteName, "remote", alignment: .trailing)
                }
                HStack(spacing: 26) {
                    pane(.local)
                    pane(.remote)
                }
                if !model.connection.isEmpty {
                    Text(model.connection)
                        .font(.system(size: 12))
                        .foregroundColor(Color(MdPalette.secondary))
                }
            }
            queue.frame(minHeight: 110, idealHeight: 170, maxHeight: 210)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(background)
    }

    private func machine(_ name: String, _ label: String, alignment: Alignment) -> some View {
        HStack(spacing: 8) {
            Text(name.isEmpty ? model.label(label) : name)
                .font(.system(size: 20, weight: .medium))
                .lineLimit(1)
            Text(model.label(label))
                .font(.system(size: 12))
                .padding(.horizontal, 6)
                .frame(height: 20)
                .background(label == "local" ? Color(MdPalette.color(0x808080, 0xFFFFFF, alpha: 0.22))
                            : Color(MdPalette.color(0x00FF00, 0x33DD36, alpha: 0.20)))
                .cornerRadius(3)
        }
        .frame(maxWidth: .infinity, alignment: alignment)
    }

    private func direction(_ side: MdTransferSide, symbol: String) -> some View {
        Button(action: { send(.send(side)) }) {
            Label(model.label("send"), systemImage: symbol)
        }
        .disabled(!model.canSend(side))
        .foregroundColor(Color(model.conflictSide == side ? MdPalette.accentText : MdPalette.text))
        .help(model.label(side == .local ? "destination" : "source"))
    }

    private func icon(_ label: String, _ symbol: String, disabled: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 14)
                .accessibilityLabel(Text(model.label(label)))
        }
        .disabled(disabled)
        .help(model.label(label))
    }

    private func pane(_ side: MdTransferSide) -> some View {
        let pane = model[side]
        let disabled = model.sending || (side == .remote && !model.allowed)
        let path = side == .remote && model.windows && pane.path == "/" ? model.label("drives") : pane.path
        return VStack(spacing: 0) {
            HStack(spacing: 5) {
                icon("back", "chevron.left", disabled: pane.history.isEmpty) { send(.back(side)) }
                icon("up", "arrow.up", disabled: pane.path.isEmpty) { send(.parent(side)) }
                icon("home", "house", disabled: side == .local && pane.home.isEmpty) {
                    send(.browse(side, pane.home))
                }
                MdTransferPath(path: path) { send(.browse(side, $0)) }.frame(height: 22)
                icon("refresh", "arrow.clockwise", disabled: pane.path.isEmpty) {
                    send(.browse(side, pane.path))
                }
                Toggle(model.label("hidden"), isOn: Binding(
                    get: { pane.pending?.hidden ?? pane.hidden }, set: { send(.hidden(side, $0)) }
                ))
                .labelsHidden()
                .disabled(pane.path.isEmpty)
                .help(model.label("hidden"))
            }
            .padding(8)
            if !pane.error.isEmpty {
                Text(pane.error)
                    .font(.system(size: 11))
                    .foregroundColor(Color(MdPalette.danger))
                    .lineLimit(2)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 4)
            }
            Divider()
            MdTransferTable(
                rows: pane.rows, selection: pane.selection,
                headers: ["name", "modified", "size"].map(model.label),
                locale: model.locale,
                select: { send(.select(side, $0)) },
                open: { send(.open(side, $0)) },
                drop: side == .remote && model.canDrop ? { send(.drop($0)) } : nil
            )
        }
        .disabled(disabled)
        .frame(minWidth: 240, minHeight: 150, maxHeight: .infinity)
        .background(Color(MdPalette.surface))
        .cornerRadius(3)
        .overlay(RoundedRectangle(cornerRadius: 3)
            .stroke(model.selectedSide == side ? Color(MdPalette.accent) : border, lineWidth: 1)
            .allowsHitTesting(false))
    }

    private var queue: some View {
        VStack(spacing: 0) {
            Text(model.label("jobs")).font(.system(size: 15, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            Divider()
            jobColumns([
                model.label("name"), model.label("status"), model.label("size"),
                model.label("source"), model.label("destination"),
            ]) { EmptyView() }
            .foregroundColor(Color(MdPalette.secondary))
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.jobs) { job in
                        jobColumns([job.name, job.status, job.size, job.source, job.destination],
                                   symbol: job.download ? "arrow.left" : "arrow.right") {
                            if job.resume || job.cancel {
                                Button(model.label(job.resume ? "resume" : "cancel")) {
                                    send(.job(job))
                                }
                                .buttonStyle(BorderlessButtonStyle())
                                .disabled(!model.allowed)
                            }
                        }
                        Divider()
                    }
                }
            }
        }
        .background(Color(MdPalette.surface))
        .cornerRadius(3)
        .overlay(RoundedRectangle(cornerRadius: 3).stroke(border, lineWidth: 1).allowsHitTesting(false))
    }

    private func jobColumns<T: View>(_ values: [String], symbol: String? = nil,
                                     @ViewBuilder action: () -> T) -> some View {
        HStack(spacing: 8) {
            Group {
                if let symbol = symbol {
                    Image(systemName: symbol)
                } else {
                    Color.clear
                }
            }
            .frame(width: 14)
            ForEach(values.indices, id: \.self) { index in
                Text(values[index]).lineLimit(1).truncationMode(.middle)
                    .help(values[index])
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            action().frame(width: 68)
        }
        .padding(.horizontal, 8)
        .font(.system(size: 12))
        .frame(height: 22)
    }
}

@available(macOS 11, *)
private struct MdTransferPath: NSViewRepresentable {
    let path: String
    let commit: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.font = .systemFont(ofSize: 12)
        field.target = context.coordinator
        field.action = #selector(Coordinator.submit(_:))
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.commit = commit
        if coordinator.path != path {
            coordinator.path = path
            field.stringValue = path
        }
        field.toolTip = path
    }

    final class Coordinator: NSObject {
        var path: String?
        var commit: ((String) -> Void)?

        @objc func submit(_ field: NSTextField) { commit?(field.stringValue) }
    }
}

@available(macOS 11, *)
private struct MdTransferTable: NSViewRepresentable {
    let rows: [MdTransferRow]
    let selection: Set<String>
    let headers: [String]
    let locale: Locale?
    let select: (Set<String>) -> Void
    let open: (String) -> Void
    let drop: (([String]) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(locale: locale) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.rowHeight = 22
        table.intercellSpacing.height = 0
        table.style = .plain
        table.backgroundColor = MdPalette.surface
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for (index, width) in [190.0, 122.0, 75.0].enumerated() {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(index)))
            column.title = headers[index]
            column.width = CGFloat(width)
            table.addTableColumn(column)
        }
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.openRow(_:))
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        let coordinator = context.coordinator
        coordinator.select = select
        coordinator.open = open
        coordinator.drop = drop
        if drop != nil {
            table.registerForDraggedTypes([.fileURL])
        } else {
            table.unregisterDraggedTypes()
        }
        for (index, column) in table.tableColumns.enumerated() where column.title != headers[index] {
            column.title = headers[index]
        }
        let rowsChanged = coordinator.rows != rows
        guard rowsChanged || coordinator.selection != selection else { return }
        coordinator.updating = true
        coordinator.selection = selection
        if rowsChanged {
            coordinator.rows = rows
            table.reloadData()
        }
        let indexes = selection.isEmpty ? IndexSet() :
            IndexSet(rows.indices.filter { selection.contains(rows[$0].name) })
        if indexes != table.selectedRowIndexes {
            table.selectRowIndexes(indexes, byExtendingSelection: false)
        }
        coordinator.updating = false
    }

    final class Coordinator: NSObject, NSTableViewDelegate, NSTableViewDataSource {
        var rows: [MdTransferRow] = []
        var selection: Set<String> = []
        var select: ((Set<String>) -> Void)?
        var open: ((String) -> Void)?
        var updating = false

        private let locale: Locale?
        private let dateFormatter = DateFormatter()
        private lazy var byteFormatter: MeasurementFormatter = {
            let formatter = MeasurementFormatter()
            if let locale = locale { formatter.locale = locale }
            formatter.unitOptions = .providedUnit
            formatter.unitStyle = .short
            formatter.numberFormatter.maximumFractionDigits = 2
            return formatter
        }()

        init(locale: Locale?) {
            self.locale = locale
            super.init()
            if let locale = locale { dateFormatter.locale = locale }
            dateFormatter.dateStyle = .short
            dateFormatter.timeStyle = .short
        }

        private func formatSize(_ size: UInt64) -> String {
            let count = Int64(clamping: size)
            guard let locale = locale else {
                return ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
            }
            if #available(macOS 12, *) {
                return count.formatted(.byteCount(style: .file).locale(locale))
            }
            let units: [UnitInformationStorage] = [
                .bytes, .kilobytes, .megabytes, .gigabytes, .terabytes, .petabytes, .exabytes,
            ]
            let bytes = Measurement(value: Double(count), unit: UnitInformationStorage.bytes)
            let unit = units.last { bytes.converted(to: $0).value >= 1 } ?? .bytes
            return byteFormatter.string(from: bytes.converted(to: unit))
        }

        private static let icons = ["internaldrive", "folder", "doc"].reduce(into: [String: NSImage]()) {
            $0[$1] = NSImage(systemSymbolName: $1, accessibilityDescription: nil)
        }

        var drop: (([String]) -> Void)?

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                       proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
            guard drop != nil, info.draggingSourceOperationMask.contains(.copy),
                  info.draggingPasteboard.availableType(from: [.fileURL]) != nil else { return [] }
            tableView.setDropRow(-1, dropOperation: .on)
            return .copy
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                       row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            guard let drop = drop,
                  let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                      options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else { return false }
            drop(urls.map(\.path))
            return true
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard rows.indices.contains(row), let id = column?.identifier else { return nil }
            let entry = rows[row]
            let reused = tableView.makeView(withIdentifier: id, owner: nil)
            if id.rawValue == "0" {
                let cell = reused as? MdTransferNameCell ?? MdTransferNameCell(id)
                let symbol = entry.type == 3 ? "internaldrive" : entry.directory ? "folder" : "doc"
                cell.icon.image = Self.icons[symbol]
                cell.text.stringValue = entry.name
                return cell
            }
            var value = ""
            switch id.rawValue {
            case "1":
                if entry.modified > 0 {
                    value = dateFormatter.string(from: Date(timeIntervalSince1970: Double(entry.modified)))
                }
            case "2":
                if !entry.directory {
                    value = formatSize(entry.size)
                }
            default: break
            }
            let text = reused as? NSTextField ?? NSTextField(labelWithString: "")
            text.identifier = id
            text.font = .systemFont(ofSize: 12)
            text.lineBreakMode = .byTruncatingMiddle
            text.stringValue = value
            return text
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? NSTableView else { return }
            select?(Set(table.selectedRowIndexes.filter { rows.indices.contains($0) }.map { rows[$0].name }))
        }

        @objc func openRow(_ table: NSTableView) {
            let row = table.clickedRow
            guard rows.indices.contains(row), rows[row].directory else { return }
            open?(rows[row].name)
        }
    }
}

@available(macOS 11, *)
private final class MdTransferNameCell: NSStackView {
    let text = NSTextField(labelWithString: "")
    let icon = NSImageView()

    init(_ id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        spacing = 6
        text.font = .systemFont(ofSize: 12)
        text.lineBreakMode = .byTruncatingMiddle
        addArrangedSubview(icon)
        icon.contentTintColor = .secondaryLabelColor
        icon.widthAnchor.constraint(equalToConstant: 15).isActive = true
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addArrangedSubview(text)
    }

    required init?(coder: NSCoder) { return nil }
}
