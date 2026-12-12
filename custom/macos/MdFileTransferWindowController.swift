import Cocoa
import FlutterMacOS
import SwiftUI

@available(macOS 11, *)
final class MdFileTransferWindowController {
    private let sessionID: UUID
    private let channel: FlutterMethodChannel
    private weak var window: NSWindow?
    private let model: MdFileTransferViewModel
    private var host: NSView?
    private var bridgeObserver: UUID?
    private var conflictID: String?
    private var showingFlutter = false
    private let directoryQueue = DispatchQueue(label: "mydesk.file-transfer.rows", qos: .userInitiated)
    private let oldTitle: String
    private let wasMovable: Bool
    private let oldTitleVisibility: NSWindow.TitleVisibility
    private let oldTitlebarTransparency: Bool

    static func register(_ registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "mydesk/file_transfer",
                                           binaryMessenger: registrar.messenger)
        var controller: MdFileTransferWindowController?
        let rememberWindow = MdNative.releaseOnClose(registrar) { _ in
            controller?.detach()
            controller = nil
            channel.setMethodCallHandler(nil)
        }
        channel.setMethodCallHandler { [weak registrar, weak channel] call, result in
            guard let channel = channel else { result(nil); return }
            rememberWindow()
            switch call.method {
            case "available":
                result((try? MdBridge.shared.fileTransferSessions()) != nil)
            case "attach":
                guard controller == nil, let flutterView = registrar?.view, let window = flutterView.window,
                      let flutter = window.contentViewController as? FlutterViewController,
                      flutterView === flutter.view || flutterView.isDescendant(of: flutter.view),
                      let args = call.arguments as? [String: Any],
                      let value = args["sessionID"] as? String, let id = UUID(uuidString: value)
                else { result(false); return }
                let root = flutter.view
                guard root.bounds.width > 0, root.bounds.height > 0 else { result(false); return }
                do {
                    try MdBridge.shared.openFileTransferWindow(id)
                    let made = MdFileTransferWindowController(
                        sessionID: id, window: window, channel: channel, args: args
                    )
                    guard made.attach(to: root) else {
                        made.detach()
                        result(false)
                        return
                    }
                    controller = made
                    result(true)
                } catch {
                    NSLog("Native file transfer initialization: %@", String(describing: error))
                    result(false)
                }
            default:
                guard let active = controller,
                      let args = call.arguments as? [String: Any],
                      let value = args["sessionID"] as? String,
                      UUID(uuidString: value) == active.sessionID
                else { result(nil); return }
                if call.method == "detach" {
                    active.detach()
                    controller = nil
                    result(nil)
                } else {
                    active.receive(call.method, args: args, result: result)
                }
            }
        }
    }

    private init(sessionID: UUID, window: NSWindow, channel: FlutterMethodChannel,
                 args: [String: Any]) {
        self.sessionID = sessionID
        self.window = window
        self.channel = channel
        oldTitle = window.title
        wasMovable = window.isMovable
        oldTitleVisibility = window.titleVisibility
        oldTitlebarTransparency = window.titlebarAppearsTransparent
        model = MdFileTransferViewModel(args)
        window.title = args["title"] as? String ?? window.title
    }

    private func attach(to view: NSView) -> Bool {
        let hosted = NSHostingView(rootView: MdSwiftFileTransfer(model: model) {
            [weak self] action in self?.perform(action)
        })
        if #available(macOS 13, *) { hosted.sizingOptions = [] }
        hosted.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosted)
        NSLayoutConstraint.activate([
            hosted.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosted.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosted.topAnchor.constraint(equalTo: view.topAnchor),
            hosted.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host = hosted
        guard let window = window, hosted.window === window else { return false }
        window.isMovable = true
        window.titleVisibility = .visible
        window.titlebarAppearsTransparent = false
        bridgeObserver = MdBridge.shared.addEventObserver { [weak self] in self?.readLocalResult($0) }
        return true
    }

    private func detach() {
        if let observer = bridgeObserver {
            MdBridge.shared.removeEventObserver(observer)
            bridgeObserver = nil
        }
        dismissConflict()
        host?.removeFromSuperview()
        host = nil
        window?.title = oldTitle
        window?.isMovable = wasMovable
        window?.titleVisibility = oldTitleVisibility
        window?.titlebarAppearsTransparent = oldTitlebarTransparency
        do {
            try MdBridge.shared.closeFileTransferWindow(sessionID)
        } catch {
            NSLog("Closing native file transfer bridge: %@", String(describing: error))
        }
    }

    private func receive(_ method: String, args: [String: Any], result: @escaping FlutterResult) {
        switch method {
        case "ready":
            model.windows = args["windows"] as? Bool ?? false
            model.remoteName = args["remoteName"] as? String ?? model.remoteName
            model.connection = ""
            model.allowed = args["allowed"] as? Bool ?? false
            startPane(.local, options: args["local"] as? [String: Any] ?? [:])
            startPane(.remote, options: args["remote"] as? [String: Any] ?? [:])
        case "state":
            let wasAllowed = model.allowed
            let connected = args["connected"] as? Bool ?? false
            model.allowed = args["allowed"] as? Bool ?? false
            model.connection = connected ? "" : model.label("disconnected")
            if !model.allowed {
                model.remote.pending = nil
                model.remote.selection = []
                dismissConflict()
            } else if !wasAllowed {
                browse(.remote, model.remote.path)
            }
        case "jobs":
            let jobs = (args["rows"] as? [[String: Any]] ?? []).compactMap(MdTransferJob.init)
            if model.jobs != jobs { model.jobs = jobs }
        case "refresh":
            for side in MdTransferSide.allCases where model[side].pending == nil {
                if !model[side].path.isEmpty { browse(side, model[side].path) }
            }
        case "showFlutter":
            showingFlutter = args["show"] as? Bool ?? false
            host?.isHidden = showingFlutter && conflictID == nil
        case "overwrite":
            overwrite(args, result: result)
            return
        default:
            result(FlutterMethodNotImplemented)
            return
        }
        result(nil)
    }

    private func startPane(_ side: MdTransferSide, options: [String: Any]) {
        var pane = model[side]
        pane.home = options["home"] as? String ?? ""
        if pane.path.isEmpty { pane.hidden = options["hidden"] as? Bool ?? false }
        let saved = options["path"] as? String ?? ""
        let target = pane.path.isEmpty ? (saved.isEmpty ? pane.home : saved) : pane.path
        model[side] = pane
        browse(side, target, fallback: target == pane.home ? nil : pane.home)
    }

    private func perform(_ action: MdTransferAction) {
        switch action {
        case let .browse(side, path):
            browse(side, path)
        case let .back(side):
            guard let path = model[side].history.last else { return }
            browse(side, path, navigation: .back)
        case let .parent(side):
            browse(side, "", navigation: .parent)
        case let .open(side, name):
            browse(side, name, navigation: .entry)
        case let .hidden(side, show):
            browse(side, model[side].path, hidden: show)
        case let .select(side, names):
            model.selectedSide = side
            model[side].selection = names
        case let .drop(paths):
            guard model.canDrop, !paths.isEmpty else { return }
            model.sending = true
            invoke("sendFiles", ["local": true, "entries": paths.map { ["dropPath": $0] }]) { [weak self] value in
                guard let self = self else { return }
                self.model.sending = false
                if value is FlutterError {
                    self.model.remote.error = self.model.label("sendError", fallback: self.model.label("error"))
                }
            }
        case let .send(side):
            send(side)
        case let .job(job):
            invoke(job.resume ? "resume" : "cancel", ["actionID": job.id]) { [weak self] value in
                if let self = self, value is FlutterError {
                    self.model.connection = self.model.label("jobActionError", fallback: self.model.label("error"))
                }
            }
        }
    }

    private func browse(_ side: MdTransferSide, _ path: String,
                        navigation: MdTransferNavigation = .path, hidden: Bool? = nil,
                        fallback: String? = nil) {
        guard !model.sending, side == .local || model.allowed else { return }
        let pane = model[side]
        let request = MdTransferRequest(
            id: UUID(), hidden: hidden ?? pane.hidden, back: navigation == .back,
            fallback: fallback
        )
        model[side].pending = request
        model[side].error = ""
        if side == .remote {
            invoke("readRemoteDirectory", [
                "requestID": request.id.uuidString, "path": path, "current": pane.path,
                "includeHidden": request.hidden, "navigation": navigation.rawValue,
            ]) { [weak self] value in
                guard let self = self, self.model.remote.pending?.id == request.id else { return }
                guard let response = value as? [String: Any],
                      response["sessionID"] as? String == self.sessionID.uuidString.lowercased(),
                      response["requestID"] as? String == request.id.uuidString
                else { self.failed(side); return }
                if let path = response["path"] as? String, !path.isEmpty,
                   let entries = response["entries"] {
                    self.prepare(side, requestID: request.id, path: path) {
                        (entries as? [[String: Any]])?.compactMap(MdTransferRow.init)
                    }
                } else {
                    self.failed(side, message: response["error"] as? String)
                }
            }
        } else {
            let target: String
            switch navigation {
            case .parent:
                target = pane.path == "/" ? "/" : (pane.path as NSString).deletingLastPathComponent
            case .entry:
                target = (pane.path as NSString).appendingPathComponent(path)
            default:
                target = path
            }
            do {
                try MdBridge.shared.requestFileTransferLocalDirectory(
                    requestID: request.id, path: target, includeHidden: request.hidden,
                    windowID: sessionID
                )
            } catch {
                let detail = String(describing: error)
                NSLog("Native local directory read: %@", detail)
                failed(side, message: model.label("directoryReadError", fallback: detail))
            }
        }
    }

    private func readLocalResult(_ event: MdBridgeEvent) {
        switch event {
        case let .fileTransferLocalDirectory(id, directory) where id == model.local.pending?.id:
            prepare(.local, requestID: id, path: directory.path) {
                directory.entries.map(MdTransferRow.init)
            }
        case let .fileTransferLocalDirectoryError(id, message) where id == model.local.pending?.id:
            NSLog("Native local directory read: %@", message)
            failed(.local, message: model.label("directoryReadError", fallback: message))
        default:
            break
        }
    }

    private func prepare(_ side: MdTransferSide, requestID: UUID, path: String,
                         rows: @escaping () -> [MdTransferRow]?) {
        directoryQueue.async { [weak self] in
            let sorted = rows()?.sorted {
                if $0.directory != $1.directory { return $0.directory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.host != nil,
                      self.model[side].pending?.id == requestID else { return }
                if let sorted = sorted {
                    self.accept(side, path: path, rows: sorted)
                } else {
                    self.failed(side)
                }
            }
        }
    }

    private func accept(_ side: MdTransferSide, path: String, rows: [MdTransferRow]) {
        var pane = model[side]
        guard let request = pane.pending else { return }
        if pane.path != path {
            if request.back {
                _ = pane.history.popLast()
            } else if !pane.path.isEmpty {
                pane.history.append(pane.path)
            }
            pane.selection = []
        }
        pane.path = path
        pane.hidden = request.hidden
        pane.rows = rows
        if !pane.selection.isEmpty { pane.selection.formIntersection(rows.lazy.map(\.name)) }
        pane.pending = nil
        model[side] = pane
        invoke("commitDirectory", [
            "local": side == .local, "path": path, "includeHidden": pane.hidden,
        ])
    }

    private func failed(_ side: MdTransferSide, message: String? = nil) {
        let request = model[side].pending
        model[side].pending = nil
        if let fallback = request?.fallback {
            browse(side, fallback, hidden: request?.hidden)
        } else {
            model[side].error = message ?? model.label("error")
        }
    }

    private func send(_ side: MdTransferSide) {
        guard model.canSend(side) else { return }
        let pane = model[side]
        let rows = pane.rows.filter { $0.type != 3 && pane.selection.contains($0.name) }
        model.sending = true
        model.selectedSide = side
        invoke("sendFiles", [
            "local": side == .local,
            "entries": rows.map { row -> [String: Any] in
                ["name": row.name, "entry_type": row.type]
            },
        ]) { [weak self] value in
            guard let self = self else { return }
            self.model.sending = false
            if value is FlutterError {
                self.model[side].error = self.model.label("sendError", fallback: self.model.label("error"))
            } else {
                self.model[side].selection = []
            }
        }
    }

    private func overwrite(_ args: [String: Any], result: @escaping FlutterResult) {
        guard let window = window, model.allowed, conflictID == nil,
              let action = args["actionID"] as? String, let file = args["fileIndex"] as? String,
              let upload = args["upload"] as? Bool
        else { result(nil); return }
        let id = "\(sessionID):\(action):\(file):\(upload)"
        conflictID = id
        host?.isHidden = false
        model.selectedSide = upload ? .local : .remote
        model.conflictSide = model.selectedSide
        var alert = args
        alert["id"] = id
        alert["style"] = "warning"
        alert["cancel"] = 2
        MdNativeAlert.show(alert, in: window) { [weak self] answer in
            self?.model.conflictSide = nil
            self?.conflictID = nil
            if let self = self { self.host?.isHidden = self.showingFlutter }
            result(answer)
        }
    }

    private func dismissConflict() {
        if let id = conflictID, let window = window {
            MdNativeAlert.dismiss(in: window, ids: [id])
        }
    }

    private func invoke(_ method: String, _ args: [String: Any],
                        reply: FlutterResult? = nil) {
        var payload = args
        payload["sessionID"] = sessionID.uuidString.lowercased()
        channel.invokeMethod(method, arguments: payload, result: reply)
    }
}
