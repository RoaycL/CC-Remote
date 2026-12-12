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
    var transferable: Bool { type != 3 && name != "." && name != ".." }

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
    enum State: String { case none, inProgress, done, error, paused }

    let id: Int
    let download: Bool
    let name: String
    let status: String
    let size: String
    let source: String
    let destination: String
    let resume: Bool
    let cancel: Bool
    let state: State?
    let percent: Double?
    let error: String?
    let succeeded: Bool
    let localResultPath: String?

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
        state = (row["state"] as? String).flatMap(State.init(rawValue:))
        let fraction = (row["percent"] as? NSNumber)?.doubleValue
        percent = fraction.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
        error = (row["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        succeeded = state == .done && (row["succeeded"] as? Bool == true)
        if succeeded, download, let path = row["localResultPath"] as? String, path.hasPrefix("/") {
            localResultPath = path
        } else {
            localResultPath = nil
        }
    }
}

enum MdTransferJobAction: String {
    case resume, cancel

    func applies(to job: MdTransferJob) -> Bool {
        self == .resume ? job.resume : job.cancel
    }
}

enum MdTransferConnection: String { case connecting, connected, disconnected }

struct MdTransferPane {
    var home = ""
    var path = ""
    var history: [String] = []
    var hidden = false
    var pending: MdTransferRequest?
    var rows: [MdTransferRow] = []
    var selection: Set<String> = []
    var error = ""
    var freeBytes: UInt64?
}

@available(macOS 11, *)
final class MdFileTransferViewModel: ObservableObject {
    let localName: String
    private let labels: [String: String]
    let locale: Locale?
    let format: MdTransferFormat
    @Published var remoteName: String
    @Published var connection: MdTransferConnection = .connecting
    @Published var allowed = false
    @Published var windows = false
    @Published var sending = false
    @Published var local = MdTransferPane()
    @Published var remote = MdTransferPane()
    @Published var conflictSide: MdTransferSide?
    @Published var jobs: [MdTransferJob] = []
    @Published var jobError = ""

    init(_ args: [String: Any]) {
        labels = args["labels"] as? [String: String] ?? [:]
        let locale = (args["locale"] as? String).map { Locale(identifier: $0) }
        self.locale = locale
        format = MdTransferFormat(locale: locale)
        localName = args["localName"] as? String ?? ""
        remoteName = args["remoteName"] as? String ?? ""
    }

    func label(_ key: String) -> String { labels[key] ?? key }

    func label(_ key: String, fallback: String) -> String { labels[key] ?? fallback }

    func copy(_ english: String, _ simplified: String, _ traditional: String) -> String {
        guard locale?.languageCode == "zh" else { return english }
        return locale?.regionCode == "TW" ? traditional : simplified
    }

    var createFolderLabel: String { copy("New folder", "新建文件夹", "新增資料夾") }

    var canCreateLocalFolder: Bool {
        allowed && canBrowse(.local) && local.pending == nil && local.path.hasPrefix("/")
    }

    func canBrowse(_ side: MdTransferSide) -> Bool { !sending && (side == .local || allowed) }

    var canClearFinished: Bool {
        jobs.contains { $0.state == .done || $0.state == .error }
    }

    func canUse(_ action: MdTransferJobAction) -> Bool {
        allowed && jobs.contains(where: action.applies(to:))
    }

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
        let pane = self[side]
        return allowed && !sending && !pane.selection.isEmpty && local.pending == nil && remote.pending == nil &&
            !local.path.isEmpty && !remote.path.isEmpty && !(windows && remote.path == "/") &&
            pane.rows.contains { $0.transferable && pane.selection.contains($0.name) }
    }
}

enum MdTransferAction {
    case close, createFolder, clearFinished, reveal(Int)
    case browse(MdTransferSide, String), back(MdTransferSide), parent(MdTransferSide)
    case open(MdTransferSide, String), hidden(MdTransferSide, Bool)
    case select(MdTransferSide, Set<String>), send(MdTransferSide)
    case job(MdTransferJobAction, Int), jobs(MdTransferJobAction)
    case drop([String])
}

@available(macOS 11, *)
struct MdSwiftFileTransfer: View {
    @ObservedObject var model: MdFileTransferViewModel
    let send: (MdTransferAction) -> Void

    var body: some View {
        GeometryReader { geometry in
            let paneWidth = max(0, (geometry.size.width - 176) / 2)
            let queueWidth = max(0, geometry.size.width - 56)
            VStack(spacing: 0) {
                header
                VStack(spacing: 12) {
                    HStack(spacing: 12) {
                        pane(.local, width: paneWidth)
                        directions.frame(width: 96)
                        pane(.remote, width: paneWidth)
                    }
                    .frame(maxHeight: .infinity)
                    queue(width: queueWidth)
                        .frame(height: min(222, geometry.size.height * 0.28))
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 24)
            }
        }
        .background(Color(MdTransferColor.canvas))
        .ignoresSafeArea()
    }

    private var header: some View {
        let connected = model.connection == .connected
        let title = model.remoteName.isEmpty ? model.label("fileTransfer") :
            model.copy("Transfer files with {0}", "和{0}传文件", "與{0}傳送檔案")
                .replacingOccurrences(of: "{0}", with: model.remoteName)
        let connection = connected ? model.copy("Connected", "已连接", "已連線") :
            model.label(model.connection.rawValue)
        return HStack(spacing: 14) {
            icon(model.label("back"), "chevron.left", size: 36, fill: MdTransferColor.button,
                 tint: MdTransferColor.backIcon) {
                send(.close)
            }
            Text(title)
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(Color(MdTransferColor.text))
                .lineLimit(1)
                .help(title)
            Spacer(minLength: 24)
                .frame(maxHeight: .infinity)
                .background(MdTransferWindowDrag())
            HStack(spacing: 6) {
                Circle()
                    .fill(Color(connected ? MdTransferColor.connectedDot : MdTransferColor.muted))
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(connection)
                    .font(.system(size: 12, weight: .bold))
                    .lineLimit(1)
            }
            .foregroundColor(Color(connected ? MdTransferColor.badgeText : MdTransferColor.secondary))
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background(Capsule().fill(Color(connected ? MdTransferColor.badge : MdTransferColor.button)))
        }
        .padding(.horizontal, 28)
        .frame(height: 64)
    }

    private var directions: some View {
        VStack(spacing: 10) {
            direction(.local, symbol: "arrow.right")
            direction(.remote, symbol: "arrow.left")
            Text(model.copy("Select files to send", "选中文件后\n点发送", "選取檔案後\n點傳送"))
                .font(.system(size: 11))
                .foregroundColor(Color(MdTransferColor.muted))
                .multilineTextAlignment(.center)
        }
    }

    private func direction(_ side: MdTransferSide, symbol: String) -> some View {
        let enabled = model.canSend(side)
        let label = model.label("send")
        return Button(action: { send(.send(side)) }) {
            HStack(spacing: 4) {
                if side == .remote { Image(systemName: symbol) }
                Text(label)
                if side == .local { Image(systemName: symbol) }
            }
            .font(.system(size: 13, weight: .bold))
            .foregroundColor(enabled ? .white : Color(MdTransferColor.muted))
            .frame(width: 88, height: 34)
            .background(Capsule().fill(Color(enabled ? MdTransferColor.accent : MdTransferColor.button)))
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(!enabled)
        .accessibilityLabel(Text(side == .local
            ? model.copy("Send to remote", "发送到远端", "傳送到遠端")
            : model.copy("Send to this computer", "发送到本机", "傳送到本機")))
    }

    private func pane(_ side: MdTransferSide, width: CGFloat) -> some View {
        let pane = model[side]
        let columns = MdTransferColumns(scale: min(1, width / 552))
        let enabled = model.canBrowse(side)
        let permissionDenied = side == .remote && model.connection == .connected && !model.allowed
        let message = permissionDenied
            ? model.copy("File transfer permission denied", "没有文件传输权限", "沒有檔案傳輸權限")
            : pane.error
        return card(conflict: model.conflictSide == side) {
            VStack(spacing: 0) {
                paneTitle(side, freeBytes: pane.freeBytes)
                paneToolbar(side, pane: pane)
                    .disabled(!enabled)
                directoryHeader(side, pane: pane, columns: columns)
                    .disabled(!enabled)
                if !message.isEmpty {
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundColor(Color(MdTransferColor.danger))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }
                MdTransferTable(
                    rows: pane.rows, selection: pane.selection, enabled: enabled, columns: columns,
                    format: model.format, folder: model.copy("Folder", "文件夹", "資料夾"),
                    drive: model.copy("Drive", "磁盘", "磁碟"), file: model.copy("File", "文件", "檔案"),
                    select: { send(.select(side, $0)) }, open: { send(.open(side, $0)) },
                    drop: side == .remote && model.canDrop ? { send(.drop($0)) } : nil
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(Group {
                    if pane.pending != nil && pane.rows.isEmpty {
                        ProgressView().controlSize(.small)
                    } else if !pane.path.isEmpty && pane.rows.isEmpty && message.isEmpty {
                        Text(model.label("empty"))
                            .font(.system(size: 12))
                            .foregroundColor(Color(MdTransferColor.muted))
                    }
                }.allowsHitTesting(false))
                paneFooter(pane)
            }
        }
        .frame(width: width)
    }

    private func paneTitle(_ side: MdTransferSide, freeBytes: UInt64?) -> some View {
        let local = side == .local
        let label = model.label(local ? "local" : "remote")
        let name = local ? model.localName : model.remoteName
        return HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(Color(local ? MdTransferColor.secondary : MdTransferColor.badgeText))
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(Color(local ? MdTransferColor.button : MdTransferColor.badge))
                .cornerRadius(6)
            Text(name.isEmpty ? label : name)
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(Color(MdTransferColor.text))
                .lineLimit(1)
                .help(name)
            Spacer(minLength: 0)
            if let bytes = freeBytes {
                Text(model.copy("{0} available", "可用 {0}", "可用 {0}")
                    .replacingOccurrences(of: "{0}", with: model.format.bytes(bytes)))
                    .font(.system(size: 12))
                    .foregroundColor(Color(MdTransferColor.muted))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .frame(height: 44)
    }

    private func paneToolbar(_ side: MdTransferSide, pane: MdTransferPane) -> some View {
        let atDriveList = side == .remote && model.windows && pane.path == "/"
        let path = atDriveList ? model.label("drives") : pane.path
        return HStack(spacing: 6) {
            icon(model.label("back"), "chevron.left", disabled: pane.history.isEmpty) { send(.back(side)) }
            icon(model.label("up"), "arrow.up", disabled: pane.path.isEmpty || atDriveList) { send(.parent(side)) }
            icon(model.label("refresh"), "arrow.clockwise", disabled: pane.path.isEmpty) {
                send(.browse(side, pane.path))
            }
            if side == .local {
                icon(model.createFolderLabel, "folder.badge.plus", disabled: !model.canCreateLocalFolder) {
                    send(.createFolder)
                }
            } else {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(Color(MdTransferColor.muted))
                    .frame(width: 32, height: 32)
                    .background(Color(MdTransferColor.canvas))
                    .cornerRadius(8)
                    .accessibilityLabel(Text(model.createFolderLabel))
                    .help(model.copy("Remote folder creation is unavailable", "远端新建文件夹不可用", "遠端新增資料夾無法使用"))
            }
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: 13))
                    .foregroundColor(Color(MdTransferColor.muted))
                    .accessibilityHidden(true)
                MdTransferPath(path: path, enabled: model.canBrowse(side)) {
                    send(.browse(side, $0))
                }
                .frame(height: 18)
                pathMenu(side, pane: pane)
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(Color(MdTransferColor.canvas))
            .cornerRadius(8)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    private func pathMenu(_ side: MdTransferSide, pane: MdTransferPane) -> some View {
        let menu = Menu {
            Button(model.label("home")) { send(.browse(side, pane.home)) }
                .disabled(side == .local && pane.home.isEmpty)
            Toggle(model.label("hidden"), isOn: Binding(
                get: { pane.pending?.hidden ?? pane.hidden }, set: { send(.hidden(side, $0)) }
            ))
            .disabled(pane.path.isEmpty)
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .medium))
                .frame(width: 14, height: 24)
                .accessibilityLabel(Text(model.copy("Directory options", "目录选项", "目錄選項")))
        }
        return menu.menuStyle(BorderlessButtonMenuStyle(showsMenuIndicator: false))
            .fixedSize()
            .foregroundColor(Color(MdTransferColor.secondary))
    }

    private func directoryHeader(_ side: MdTransferSide, pane: MdTransferPane,
                                 columns: MdTransferColumns) -> some View {
        let allChecked = !pane.rows.isEmpty && pane.selection.count == pane.rows.count
        let check = allChecked ? "checkmark.square.fill" : pane.selection.isEmpty ? "square" : "minus.square.fill"
        return HStack(spacing: 12) {
            Button(action: {
                send(.select(side, allChecked ? [] : Set(pane.rows.map(\.name))))
            }) {
                Image(systemName: check)
                    .font(.system(size: 16))
                    .foregroundColor(Color(pane.selection.isEmpty ? MdTransferColor.checkBorder : MdTransferColor.accent))
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(pane.rows.isEmpty)
            .accessibilityLabel(Text(model.label("selectAll")))
            .accessibilityValue(Text(allChecked ? "✓" : ""))
            columnText(model.label("name"))
                .frame(maxWidth: .infinity, alignment: .leading)
            columnText(model.label("modified")).frame(width: columns.modified, alignment: .leading)
            columnText(model.copy("Type", "类型", "類型")).frame(width: columns.type, alignment: .leading)
            columnText(model.label("size")).frame(width: columns.size, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .frame(height: 32)
        .background(Color(MdTransferColor.column))
        .overlay(separator, alignment: .top)
        .overlay(separator, alignment: .bottom)
    }

    private func paneFooter(_ pane: MdTransferPane) -> some View {
        let selected = pane.selection.isEmpty ? [] : pane.rows.filter { pane.selection.contains($0.name) }
        let count = selected.count
        let files = selected.filter { !$0.directory }
        let bytes = files.reduce(UInt64(0)) {
            let (sum, overflow) = $0.addingReportingOverflow($1.size)
            return overflow ? UInt64.max : sum
        }
        let selection = count > 0
            ? model.label("selectedCount", fallback: "{0} selected").replacingOccurrences(of: "{0}", with: String(count))
            : model.copy("No files selected", "没有选中文件", "未選取檔案")
        let total = model.copy("{0} items", "共 {0} 项", "共 {0} 個項目")
            .replacingOccurrences(of: "{0}", with: String(pane.rows.count))
        return HStack(spacing: 8) {
            Text(files.isEmpty ? selection : selection + " · " + model.format.bytes(bytes))
                .foregroundColor(Color(count == 0 ? MdTransferColor.muted : MdTransferColor.accentText))
                .lineLimit(1)
            Spacer(minLength: 0)
            Text(total)
                .foregroundColor(Color(MdTransferColor.muted))
                .lineLimit(1)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 16)
        .frame(height: 35)
        .overlay(separator, alignment: .top)
    }

    private func queue(width: CGFloat) -> some View {
        let scale = min(1, width / 1224)
        return card {
            VStack(spacing: 0) {
                queueTitle
                jobColumns(scale: scale) {
                    columnText(model.label("name"))
                } status: {
                    columnText(model.label("status"))
                } size: {
                    columnText(model.label("size"))
                } source: {
                    columnText(model.label("source"))
                } destination: {
                    columnText(model.label("destination"))
                } action: {
                    columnText(model.label("action"))
                }
                .frame(height: 30)
                .background(Color(MdTransferColor.column))
                .overlay(separator, alignment: .top)
                if !model.jobError.isEmpty {
                    Text(model.jobError)
                        .font(.system(size: 12))
                        .foregroundColor(Color(MdTransferColor.danger))
                        .lineLimit(1)
                        .help(model.jobError)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .frame(height: 24)
                }
                if model.jobs.isEmpty {
                    Text(model.label("emptyJobs"))
                        .font(.system(size: 12))
                        .foregroundColor(Color(MdTransferColor.muted))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay(separator, alignment: .top)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(model.jobs) { job in
                                jobRow(job, scale: scale)
                            }
                        }
                    }
                }
            }
        }
    }

    private var queueTitle: some View {
        HStack(spacing: 8) {
            Text(model.label("jobs"))
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(Color(MdTransferColor.text))
                .lineLimit(1)
            Text(String(model.jobs.count))
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(Color(MdTransferColor.badgeText))
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(Color(MdTransferColor.badge))
                .cornerRadius(6)
            Spacer(minLength: 0)
            queuePill(model.copy("Pause all", "全部暂停", "全部暫停"), enabled: false)
                .help(model.copy("Active transfers cannot be paused", "进行中的传输暂不支持暂停", "進行中的傳輸暫不支援暫停"))
            queueButton("resumeAll", enabled: model.canUse(.resume)) { send(.jobs(.resume)) }
            queueButton("cancelAll", enabled: model.canUse(.cancel)) { send(.jobs(.cancel)) }
            queueButton("clearFinished", enabled: model.canClearFinished) { send(.clearFinished) }
        }
        .padding(.horizontal, 16)
        .frame(height: 46)
    }

    private func queueButton(_ key: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { queuePill(model.label(key), enabled: enabled) }
            .buttonStyle(PlainButtonStyle())
            .disabled(!enabled)
    }

    private func queuePill(_ label: String, enabled: Bool) -> some View {
        Text(label)
            .font(.system(size: 12))
            .foregroundColor(Color(enabled ? MdTransferColor.secondary : MdTransferColor.muted))
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(Color(MdTransferColor.canvas))
            .cornerRadius(8)
    }

    private func jobRow(_ job: MdTransferJob, scale: CGFloat) -> some View {
        jobColumns(scale: scale) {
            HStack(spacing: 8) {
                Image(systemName: "doc")
                    .foregroundColor(Color(MdTransferColor.secondary))
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(job.name).lineLimit(1).truncationMode(.middle)
            }
            .font(.system(size: 13))
            .foregroundColor(Color(MdTransferColor.text))
            .help(job.name)
        } status: {
            jobStatus(job)
        } size: {
            jobValue(job.size)
        } source: {
            jobValue(job.source, monospaced: true)
        } destination: {
            jobValue(job.destination, monospaced: true)
        } action: {
            HStack(spacing: 4) {
                if job.resume {
                    icon(model.label("resume"), "play", size: 28, disabled: !model.allowed) {
                        send(.job(.resume, job.id))
                    }
                } else if job.cancel {
                    icon(model.label("cancel"), "xmark", size: 28, disabled: !model.allowed) {
                        send(.job(.cancel, job.id))
                    }
                } else if job.localResultPath != nil {
                    icon(model.copy("Show in Finder", "在 Finder 中显示", "在 Finder 顯示"),
                         "arrow.up.right.square", size: 28) {
                        send(.reveal(job.id))
                    }
                }
            }
        }
        .frame(height: 44)
        .overlay(separator, alignment: .top)
    }

    private func jobStatus(_ job: MdTransferJob) -> some View {
        let status = job.state == .error ? job.error ?? job.status : job.status
        return HStack(spacing: 10) {
            if job.state == .inProgress, let percent = job.percent, !job.size.isEmpty {
                Capsule()
                    .fill(Color(MdTransferColor.progressTrack))
                    .overlay(GeometryReader { geometry in
                        Capsule().fill(Color(MdTransferColor.accent))
                            .frame(width: geometry.size.width * CGFloat(percent))
                    })
                    .frame(maxWidth: 180)
                    .frame(height: 6)
                    .accessibilityHidden(true)
            } else if job.succeeded {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .bold))
                    .accessibilityHidden(true)
            }
            Text(status)
                .lineLimit(1)
                .layoutPriority(1)
        }
        .font(.system(size: 12, weight: job.succeeded ? .semibold : .regular))
        .foregroundColor(Color(job.state == .error ? MdTransferColor.danger :
                                job.succeeded ? MdTransferColor.accentText : MdTransferColor.secondary))
        .help(status)
    }

    private func jobColumns<Name: View, Status: View, Size: View, Source: View, Destination: View, Action: View>(
        scale: CGFloat, @ViewBuilder name: () -> Name, @ViewBuilder status: () -> Status,
        @ViewBuilder size: () -> Size, @ViewBuilder source: () -> Source,
        @ViewBuilder destination: () -> Destination, @ViewBuilder action: () -> Action
    ) -> some View {
        HStack(spacing: 12) {
            name().frame(width: 200 * scale, alignment: .leading)
            status().frame(maxWidth: .infinity, alignment: .leading)
            size().frame(width: 76 * scale, alignment: .leading)
            source().frame(width: 180 * scale, alignment: .leading)
            destination().frame(width: 180 * scale, alignment: .leading)
            action().frame(width: 72, alignment: .trailing)
        }
        .padding(.horizontal, 16)
    }

    private func jobValue(_ value: String, monospaced: Bool = false) -> some View {
        Text(value.isEmpty ? "—" : value)
            .font(.system(size: 12, design: monospaced ? .monospaced : .default))
            .foregroundColor(Color(MdTransferColor.secondary))
            .lineLimit(1)
            .truncationMode(.middle)
            .help(value)
    }

    private func columnText(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12))
            .foregroundColor(Color(MdTransferColor.muted))
            .lineLimit(1)
            .help(title)
    }

    private func icon(_ label: String, _ symbol: String, size: CGFloat = 32, disabled: Bool = false,
                      fill: NSColor = MdTransferColor.canvas, tint: NSColor = MdTransferColor.secondary,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size == 36 ? 15 : 14, weight: .medium))
                .foregroundColor(Color(disabled ? MdTransferColor.muted : tint))
                .frame(width: size, height: size)
                .background(Color(fill))
                .cornerRadius(8)
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(disabled)
        .accessibilityLabel(Text(label))
        .help(label)
    }

    private var separator: some View {
        Color(MdTransferColor.separator).frame(height: 1).allowsHitTesting(false)
    }

    private func card<Content: View>(conflict: Bool = false, @ViewBuilder content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16)
        return content()
            .padding(1)
            .background(Color(MdTransferColor.surface))
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color(conflict ? MdTransferColor.accent : MdTransferColor.border), lineWidth: 1)
                .allowsHitTesting(false))
    }
}

private enum MdTransferColor {
    static let canvas = MdPalette.color(0xF3F4F1, 0x141816)
    static let surface = MdPalette.color(0xFFFFFF, 0x1D2220)
    static let column = MdPalette.color(0xFAFAF8, 0x191D1B)
    static let border = MdPalette.color(0xE2E5E0, 0x2C3330)
    static let separator = MdPalette.color(0xEEF0EC, 0x262C29)
    static let button = MdPalette.color(0xE6E8E3, 0x2A302D)
    static let backIcon = MdPalette.color(0x5C6660, 0xE9EDEA)
    static let fileIcon = MdPalette.color(0x5C6660, 0x7A847E)
    static let checkBorder = MdPalette.color(0xC4C9C2, 0x4A524E)
    static let text = MdPalette.color(0x1C2320, 0xE9EDEA)
    static let secondary = MdPalette.color(0x5C6660, 0xA7B0AB)
    static let muted = MdPalette.color(0x8A938D, 0x7A847E)
    static let accent = MdPalette.color(0x16825D, 0x2FA678)
    static let accentText = MdPalette.color(0x0E5F43, 0x4CC38A)
    static let connectedDot = MdPalette.color(0x16825D, 0x4CC38A)
    static let badgeText = MdPalette.color(0x0E5F43, 0x6FD3A6)
    static let badge = MdPalette.color(0xDDF0E7, 0x173A2C)
    static let selection = MdPalette.color(0xEDF6F1, 0x15291F)
    static let progressTrack = MdPalette.color(0xE2E5E0, 0x2A302D)
    static let danger = MdPalette.color(0xE63E2A, 0xF07A66)
}

private struct MdTransferColumns {
    let scale: CGFloat
    var modified: CGFloat { 120 * scale }
    var type: CGFloat { 56 * scale }
    var size: CGFloat { 68 * scale }
}

@available(macOS 11, *)
private struct MdTransferWindowDrag: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

@available(macOS 11, *)
private struct MdTransferPath: NSViewRepresentable {
    let path: String
    let enabled: Bool
    let commit: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.textColor = MdTransferColor.text
        field.isBezeled = false
        field.drawsBackground = false
        field.lineBreakMode = .byTruncatingMiddle
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.target = context.coordinator
        field.action = #selector(Coordinator.submit(_:))
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.commit = commit
        field.isEnabled = enabled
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
    let enabled: Bool
    let columns: MdTransferColumns
    let format: MdTransferFormat
    let folder: String
    let drive: String
    let file: String
    let select: (Set<String>) -> Void
    let open: (String) -> Void
    let drop: (([String]) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.style = .plain
        table.headerView = nil
        table.rowHeight = 40
        table.intercellSpacing = .zero
        table.backgroundColor = MdTransferColor.surface
        table.gridColor = MdTransferColor.separator
        table.gridStyleMask = .solidHorizontalGridLineMask
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.autoresizingMask = [.width]

        let column = NSTableColumn(identifier: Coordinator.cellID)
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.openRow(_:))
        context.coordinator.table = table
        table.reloadData()

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        let coordinator = context.coordinator
        let previous = coordinator.view
        coordinator.view = self
        if drop != nil {
            table.registerForDraggedTypes([.fileURL])
        } else {
            table.unregisterDraggedTypes()
        }
        let reload = previous.rows != rows || previous.columns.scale != columns.scale || previous.enabled != enabled
        guard reload || previous.selection != selection ||
                table.selectedRowIndexes.isEmpty != selection.isEmpty else { return }

        coordinator.updating = true
        if reload { table.reloadData() }
        let indexes = selection.isEmpty ? IndexSet() :
            IndexSet(rows.indices.filter { selection.contains(rows[$0].name) })
        if indexes != table.selectedRowIndexes {
            table.selectRowIndexes(indexes, byExtendingSelection: false)
        }
        coordinator.updating = false
    }

    final class Coordinator: NSObject, NSTableViewDelegate, NSTableViewDataSource {
        static let cellID = NSUserInterfaceItemIdentifier("fileTransfer")
        var view: MdTransferTable
        weak var table: NSTableView?
        var updating = false

        init(_ view: MdTransferTable) { self.view = view }

        func numberOfRows(in tableView: NSTableView) -> Int { view.rows.count }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            MdTransferTableRowView()
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                       proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
            guard view.drop != nil, info.draggingSourceOperationMask.contains(.copy),
                  info.draggingPasteboard.availableType(from: [.fileURL]) != nil else { return [] }
            tableView.setDropRow(-1, dropOperation: .on)
            return .copy
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                       row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            guard let drop = view.drop,
                  let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                      options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else { return false }
            drop(urls.map(\.path))
            return true
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard view.rows.indices.contains(row) else { return nil }
            let cell = tableView.makeView(withIdentifier: Self.cellID, owner: nil) as? MdTransferTableCell
                ?? MdTransferTableCell(Self.cellID)
            let entry = view.rows[row]
            let type: String
            if entry.directory {
                type = entry.type == 3 ? view.drive : view.folder
            } else {
                let ext = (entry.name as NSString).pathExtension
                type = ext.isEmpty ? view.file : ext.uppercased()
            }
            cell.update(entry, type: type, format: view.format, columns: view.columns)
            cell.updateSelection(tableView.selectedRowIndexes.contains(row))
            cell.check.isEnabled = view.enabled
            cell.check.target = self
            cell.check.action = #selector(toggleRow(_:))
            return cell
        }

        func tableView(_ tableView: NSTableView,
                       selectionIndexesForProposedSelection proposedSelectionIndexes: IndexSet) -> IndexSet {
            view.enabled || updating ? proposedSelectionIndexes : tableView.selectedRowIndexes
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, view.enabled, let table = notification.object as? NSTableView else { return }
            view.select(Set(table.selectedRowIndexes.compactMap {
                view.rows.indices.contains($0) ? view.rows[$0].name : nil
            }))
        }

        @objc func toggleRow(_ sender: NSButton) {
            guard view.enabled, let table = table else { return }
            let row = table.row(for: sender)
            guard view.rows.indices.contains(row) else { return }
            table.window?.makeFirstResponder(table)
            var indexes = table.selectedRowIndexes
            if indexes.contains(row) {
                indexes.remove(row)
            } else {
                indexes.insert(row)
            }
            table.selectRowIndexes(indexes, byExtendingSelection: false)
        }

        @objc func openRow(_ table: NSTableView) {
            let row = table.clickedRow
            guard view.enabled, view.rows.indices.contains(row), view.rows[row].directory else { return }
            view.open(view.rows[row].name)
        }
    }
}

@available(macOS 11, *)
private final class MdTransferTableRowView: NSTableRowView {
    override var isSelected: Bool {
        didSet { (view(atColumn: 0) as? MdTransferTableCell)?.updateSelection(isSelected) }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        MdTransferColor.selection.setFill()
        NSBezierPath(rect: bounds).fill()
    }
}

@available(macOS 11, *)
private final class MdTransferTableCell: NSTableCellView {
    let check = NSButton()
    private let glyph = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let modified = NSTextField(labelWithString: "")
    private let type = NSTextField(labelWithString: "")
    private let size = NSTextField(labelWithString: "")
    private var columnWidths: [NSLayoutConstraint] = []

    private static let images = ["square", "checkmark.square.fill", "internaldrive", "folder", "doc"]
        .reduce(into: [String: NSImage]()) { images, symbol in
            images[symbol] = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        }

    init(_ id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        textField = name
        imageView = glyph
        for label in [name, modified, type, size] {
            label.font = .systemFont(ofSize: 12)
            label.textColor = MdTransferColor.secondary
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
        }
        name.textColor = MdTransferColor.text
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.setContentHuggingPriority(.defaultLow, for: .horizontal)
        size.alignment = .right

        check.isBordered = false
        check.setButtonType(.toggle)
        check.imagePosition = .imageOnly
        check.imageScaling = .scaleProportionallyDown
        glyph.imageScaling = .scaleProportionallyDown

        let file = NSStackView(views: [glyph, name])
        file.spacing = 8
        file.alignment = .centerY
        let row = NSStackView(views: [check, file, modified, type, size])
        row.spacing = 12
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        columnWidths = [modified, type, size].map { $0.widthAnchor.constraint(equalToConstant: 0) }
        NSLayoutConstraint.activate([
            check.widthAnchor.constraint(equalToConstant: 16),
            check.heightAnchor.constraint(equalToConstant: 16),
            glyph.widthAnchor.constraint(equalToConstant: 16),
            glyph.heightAnchor.constraint(equalToConstant: 16),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ] + columnWidths)
    }

    required init?(coder: NSCoder) { return nil }

    func update(_ entry: MdTransferRow, type: String, format: MdTransferFormat, columns: MdTransferColumns) {
        let symbol = entry.type == 3 ? "internaldrive" : entry.directory ? "folder" : "doc"
        glyph.image = Self.images[symbol]
        glyph.contentTintColor = entry.directory ? MdTransferColor.accentText : MdTransferColor.fileIcon
        name.stringValue = entry.name
        name.toolTip = entry.name
        check.setAccessibilityLabel(entry.name)
        modified.stringValue = format.modified(entry.modified)
        self.type.stringValue = type
        self.type.toolTip = type
        size.stringValue = entry.directory ? "—" : format.bytes(entry.size)
        for (constraint, width) in zip(columnWidths, [columns.modified, columns.type, columns.size]) {
            constraint.constant = width
        }
    }

    func updateSelection(_ selected: Bool) {
        check.state = selected ? .on : .off
        check.image = Self.images[selected ? "checkmark.square.fill" : "square"]
        check.contentTintColor = selected ? MdTransferColor.accent : MdTransferColor.checkBorder
        name.font = .systemFont(ofSize: 13, weight: selected ? .semibold : .regular)
    }
}

@available(macOS 11, *)
final class MdTransferFormat {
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
        if let locale = locale { dateFormatter.locale = locale }
        dateFormatter.dateFormat = "MM-dd HH:mm"
    }

    func modified(_ timestamp: UInt64) -> String {
        guard timestamp > 0 else { return "—" }
        return dateFormatter.string(from: Date(timeIntervalSince1970: Double(timestamp)))
    }

    func bytes(_ size: UInt64) -> String {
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
}
