import AppKit

extension MainFlutterWindow {
    @IBAction func mdShowAbout(_ sender: Any?) {
        MdAboutPanel.shared.show(in: self)
    }
}

final class MdAboutPanel: NSObject {
    static let shared = MdAboutPanel()

    private weak var panel: NSWindow?
    private weak var parent: NSWindow?

    private override init() {
        super.init()
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(parentFrameChanged(_:)),
                                                   name: name, object: nil)
        }
    }

    func show(in window: MainFlutterWindow?, options: [NSApplication.AboutPanelOptionKey: Any] = [:]) {
        let visible = Set(NSApp.windows.lazy.filter(\.isVisible).map(ObjectIdentifier.init))
        var panelOptions = options
        if let previewVersion = Bundle.main.object(forInfoDictionaryKey: "CCRemotePreviewVersion") as? String {
            panelOptions[.applicationVersion] = previewVersion
            panelOptions[.version] = ""
        }
        NSApp.orderFrontStandardAboutPanel(options: panelOptions)
        // AppKit presents the standard panel without returning its window.
        if panel?.isVisible != true {
            let opened = NSApp.windows.filter { $0.isVisible && !visible.contains(ObjectIdentifier($0)) }
            if opened.count == 1 { panel = opened.first }
        }
        parent = window
        center()
    }

    @objc private func parentFrameChanged(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === parent else { return }
        center()
    }

    private func center() {
        guard let parent = parent, parent.isVisible, let panel = panel, panel.isVisible else { return }
        let frame = parent.frame
        panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2,
                                     y: frame.midY - panel.frame.height / 2))
    }
}
