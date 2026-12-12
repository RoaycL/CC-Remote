import Cocoa
import FlutterMacOS
import SwiftUI

@available(macOS 11, *)
final class MdTerminalWindowController: NSViewController {
    private weak var owner: NSWindow?
    private let flutter: FlutterViewController
    private let channel: FlutterMethodChannel
    private let model: MdTerminalViewModel
    private let hadFullSizeContentView: Bool
    private let flutterAutoresizingMask: NSView.AutoresizingMask

    static func register(_ registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "mydesk/terminal", binaryMessenger: registrar.messenger)
        weak var controller: MdTerminalWindowController?
        let rememberWindow = MdNative.releaseOnClose(registrar) { _ in
            channel.setMethodCallHandler(nil)
            controller?.detach()
            controller = nil
        }

        channel.setMethodCallHandler { [weak registrar, weak channel] call, result in
            rememberWindow()
            switch call.method {
            case "attach":
                guard let snapshot = MdTerminalSnapshot(call.arguments), let channel = channel else {
                    result(false)
                    return
                }
                if let controller = controller {
                    controller.model.snapshot = snapshot
                    result(true)
                    return
                }
                guard let flutterView = registrar?.view, let window = flutterView.window,
                      let flutter = window.contentViewController as? FlutterViewController,
                      flutterView === flutter.view || flutterView.isDescendant(of: flutter.view) else {
                    result(false)
                    return
                }
                let made = MdTerminalWindowController(window, flutter: flutter, channel: channel, snapshot: snapshot)
                let attached = made.attach()
                if attached { controller = made }
                result(attached)
            case "update":
                if let snapshot = MdTerminalSnapshot(call.arguments) {
                    controller?.model.snapshot = snapshot
                }
                result(nil)
            case "detach":
                controller?.detach()
                controller = nil
                result(nil)
            default:
                result(FlutterMethodNotImplemented)
            }
        }
    }

    private init(_ window: NSWindow, flutter: FlutterViewController, channel: FlutterMethodChannel,
                 snapshot: MdTerminalSnapshot) {
        owner = window
        self.flutter = flutter
        self.channel = channel
        model = MdTerminalViewModel(snapshot)
        hadFullSizeContentView = window.styleMask.contains(.fullSizeContentView)
        flutterAutoresizingMask = flutter.view.autoresizingMask
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { return nil }

    override func loadView() {
        let chrome = NSHostingView(rootView: MdSwiftTerminal(
            model: model,
            close: { [weak self] in self?.owner?.performClose(nil) },
            send: { [weak self] in self?.send($0, tabKey: $1, commandID: $2) }
        ))
        if #available(macOS 13, *) { chrome.sizingOptions = [] }
        view = MdTerminalContentView(chrome: chrome, size: flutter.view.bounds.size)
    }

    private func attach() -> Bool {
        guard let window = owner, let content = view as? MdTerminalContentView else { return false }
        let flutterView = flutter.view
        let responder = window.firstResponder as? NSView
        // Let AppKit place its traffic lights above the terminal's own header.
        window.styleMask.remove(.fullSizeContentView)
        window.contentViewController = self
        addChild(flutter)
        content.viewport.addSubview(flutterView)
        flutterView.autoresizingMask = [.width, .height]
        flutterView.frame = content.viewport.bounds
        guard flutterView.window === window else {
            detach()
            return false
        }
        let previous = responder.flatMap { view in
            view === flutterView || view.isDescendant(of: flutterView) ? view : nil
        }
        window.makeFirstResponder(previous ?? flutterView)
        return true
    }

    private func detach() {
        guard let window = owner, window.contentViewController === self else { return }
        flutter.view.removeFromSuperview()
        flutter.removeFromParent()
        flutter.view.autoresizingMask = flutterAutoresizingMask
        if hadFullSizeContentView { window.styleMask.insert(.fullSizeContentView) }
        window.contentViewController = flutter
        if window.isKeyWindow { window.makeFirstResponder(flutter.view) }
    }

    private func send(_ action: MdTerminalAction, tabKey: String, commandID: String?) {
        var args = ["action": action.rawValue, "tabKey": tabKey]
        args["commandId"] = commandID
        channel.invokeMethod("action", arguments: args) { [weak self] response in
            guard response as? Bool == true, let self = self,
                  self.model.snapshot.tabKey == tabKey,
                  let window = self.owner, window.contentViewController === self,
                  window.isKeyWindow, window.attachedSheet == nil else { return }
            window.makeFirstResponder(self.flutter.view)
        }
    }
}

@available(macOS 11, *)
private final class MdTerminalContentView: NSView {
    let viewport = NSView()

    override var isFlipped: Bool { true }

    init(chrome: NSView, size: NSSize) {
        super.init(frame: NSRect(origin: .zero, size: size))
        chrome.frame = bounds
        chrome.autoresizingMask = [.width, .height]
        addSubview(chrome)
        addSubview(viewport)
        viewport.frame = MdTerminalLayout(size: size).viewport
    }

    required init?(coder: NSCoder) { return nil }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        viewport.frame = MdTerminalLayout(size: bounds.size).viewport
    }
}
