// MyDesk native main-window shell (macOS), injected after md_native.swift.
//
// The main window's content is MdShellController: a native sidebar (240 wide,
// full height) and top bar (52 high) laid out BESIDE the Flutter view, never
// over it, so clicks always reach what is drawn. Flutter keeps the page body
// and sends the shell's state ("shellUpdate"); clicks come back as
// "shellEvent" {type, id?, value?}. Until Flutter turns the shell on, the
// Flutter view fills the window exactly as before.
// Metrics are UU Mac 4.50's main window (sidebar F9F9F9, 36-pitch rows,
// 224×34 E5E5E5 selection, 50×20 status pill, 38-high toolbar capsule).

import ImageIO

private enum MdShellStyle {
    static let sidebarWidth: CGFloat = 240
    static let barHeight: CGFloat = 52
    static let sidebarBg = NSColor(md: 0xF9F9F9)
    static let selected = NSColor(md: 0xE5E5E5)
    static let hover = NSColor(md: 0xEDEDED)
    static let divider = NSColor(md: 0xF3F3F3)
    static let text = MdPalette.text
    static let textSecondary = MdPalette.secondary
    static let textMuted = MdPalette.muted
    static let accent = MdPalette.accent
    static let accentSoft = MdPalette.accentWash
    static let online = NSColor(md: 0x33DD36)
    static let offlineTile = NSColor(md: 0xB0B3B8)

    static func platformGlyph(_ symbolName: String, size: CGFloat) -> NSImage? {
        let asset: String?
        switch symbolName {
        case "apple.logo": asset = "cc-platform-apple"
        case "square.grid.2x2.fill": asset = "cc-platform-windows"
        default: asset = nil
        }
        return asset.flatMap { MdNativeMenu.openIcon($0, size: size) }
            ?? symbol(symbolName, size, weight: .semibold, fallback: "desktopcomputer")
    }

    static func sidebarActionGlyph(_ kind: String, item: [String: Any]) -> NSImage? {
        let asset: String?
        switch item["id"] as? String {
        case "assist": asset = "lucide-screen-share"
        case "favorites": asset = "lucide-bookmark"
        default: asset = kind == "grid" ? "lucide-layout-grid" : nil
        }
        let symbolName = item["symbol"] as? String ?? "square.grid.2x2.fill"
        return asset.flatMap { MdNativeMenu.openIcon($0, size: 16) }
            ?? symbol(symbolName, 14, weight: .semibold, fallback: item["fallback"] as? String)
    }

    static func symbol(_ name: String, _ size: CGFloat, weight: NSFont.Weight = .regular,
                       fallback: String? = nil) -> NSImage? {
        guard #available(macOS 11.0, *) else { return nil }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
            ?? fallback.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        return image?.withSymbolConfiguration(.init(pointSize: size, weight: weight))
    }

    static func label(_ text: String, _ font: NSFont, _ color: NSColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = font
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        field.cell?.truncatesLastVisibleLine = true
        return field
    }
}

/// A rounded text field taller than AppKit's 22 pt (UU's 30 pt inputs) with
/// its text, placeholder and caret centred vertically.
private final class MdCenteredTextFieldCell: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        let base = super.drawingRect(forBounds: rect)
        guard let font = font else { return base }
        let line = ceil(font.ascender - font.descender + font.leading)
        let inset = max(0, ((base.height - line) / 2).rounded(.down))
        return base.insetBy(dx: 0, dy: inset)
    }
}

private final class MdCenteredTextField: NSTextField {
    override class var cellClass: AnyClass? {
        get { MdCenteredTextFieldCell.self }
        set {}
    }
}

/// Views of the shell move the window on a drag over empty space, and a
/// double click there does what the system title-bar setting says.
private class MdDragView: MdPaletteView {
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": window?.performMiniaturize(nil)
            case "None": break
            default: window?.performZoom(nil)
            }
            return
        }
        window?.performDrag(with: event)
    }
}

/// A clickable area with hover tracking and a hand cursor.
private class MdHotView: MdPaletteView {
    var onClick: (() -> Void)?
    var onHover: ((Bool) -> Void)?
    private(set) var hovering = false
    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; onHover?(true) }
    override func mouseExited(with event: NSEvent) { hovering = false; onHover?(false) }
    override func resetCursorRects() {
        if onClick != nil { addCursorRect(bounds, cursor: .pointingHand) }
    }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}

@MainActor
private protocol MdShellSidebarPart: AnyObject {
    var shell: MdShellController? { get set }
    func update(_ state: [String: Any])
}

final class MdShellController: NSViewController {
    static let swiftUIPages: Bool = {
        guard #available(macOS 11, *),
              // On by default; `defaults write <bundle> md-swiftui -bool NO` opts out.
              UserDefaults.standard.object(forKey: "md-swiftui") as? Bool ?? true else { return false }
        return MdBridge.isAvailable
    }()

    private let flutter: NSViewController
    private let sidebar: MdDimmable & MdShellSidebarPart = {
        if #available(macOS 11, *), MdShellController.swiftUIPages { return MdSwiftShellSidebar() }
        return MdShellSidebar()
    }()
    // Keep the heading and controls in the same AppKit coordinate space.
    private let bar = MdShellBar()
    private let barLine = MdPaletteView()
    private lazy var deviceHeader: MdDimmable? = {
        guard #available(macOS 11, *), Self.swiftUIPages else { return nil }
        let header = MdSwiftDevicesHeader(frame: .zero)
        header.shell = self
        return header
    }()
    private var deviceGridConnect: (id: String, from: ObjectIdentifier)?
    /// Native page under the (then transparent) Flutter view.
    fileprivate let pageHost = MdPageHost()
    private var page: MdNativePage?
    private var on = false
    private var failed = false
    private var nativeCore: MdNativeCore?
    private weak var shellToolbar: NSToolbar?
    private let flutterBackground: NSColor?
    /// A full-window native page (lock cover): no sidebar or top bar.
    private var full = false
    private var incomingPage: MdIncomingPage?
    private var swiftIncomingOverlay: NSView?
    private var remoteSetupOverlay: NSView?
    fileprivate var incomingExpanded = false
    fileprivate weak var channel: FlutterMethodChannel?
    fileprivate var blocked = false
    /// A dimmed Flutter dialog is up: the Flutter view covers the whole window
    /// so the dialog centers on it and its barrier covers the native parts;
    /// Dart keeps the page in place by the inset sent with `shellInsets`.
    fileprivate var dialogFull = false
    private var sentInsets: NSRect?
    /// Images Flutter handed over once ("shellImage"), by name: key + image.
    private var images: [String: (key: String, image: NSImage)] = [:]
    private var blurred: [String: NSImage] = [:]
    private let imageQueue = DispatchQueue(label: "mydesk.shell.images", qos: .userInitiated)
    private var pendingImages: [String: String] = [:]
    private nonisolated static let blurContext = CIContext()

    func setImage(_ args: [String: Any]?) {
        guard let args = args, let key = args["key"] as? String, let name = args["name"] as? String,
              let data = (args["bytes"] as? FlutterStandardTypedData)?.data else { return }
        pendingImages[name] = key
        imageQueue.async { [weak self] in
            let cg = Self.decodeImage(data)
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.pendingImages[name] == key else { return }
                self.pendingImages[name] = nil
                guard let cg = cg else { return }
                if let old = self.images[name] { self.blurred[old.key] = nil }
                self.images[name] = (key, NSImage(cgImage: cg, size: .zero))
                if name == "avatar" { self.bar.avatarDidLoad(key) }
                (self.page as? MdScrollPage)?.imageDidLoad(key)
                if #available(macOS 11, *) { (self.page as? MdSwiftPage)?.imageDidLoad(key) }
            }
            guard name.hasPrefix("wp-"), let cg = cg, let rendered = Self.renderBlur(cg) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, let current = self.images[name], current.key == key else { return }
                let ready = NSImage(cgImage: rendered, size: current.image.size)
                self.blurred[key] = ready
                (self.page as? MdDevicePage)?.wallpaperDidBlur(key, image: ready)
                if #available(macOS 11, *) { (self.page as? MdSwiftPage)?.imageDidLoad(key) }
            }
        }
    }

    private nonisolated static func decodeImage(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    fileprivate func image(_ key: String?) -> NSImage? {
        guard let key = key else { return nil }
        return images.values.first { $0.key == key }?.image
    }

    /// Preblurred wallpaper shared by the AppKit and SwiftUI preview cards.
    fileprivate func blurredImage(_ key: String?) -> NSImage? {
        guard let key = key else { return nil }
        return blurred[key]
    }

    private nonisolated static func renderBlur(_ cg: CGImage) -> CGImage? {
        guard let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
        let input = CIImage(cgImage: cg)
        filter.setValue(input.clampedToExtent(), forKey: kCIInputImageKey)
        let coverScale = max(600 / CGFloat(cg.width), 240 / CGFloat(cg.height))
        let radius = MdPalette.wallpaperPreviewSigma / (coverScale * MdPalette.wallpaperPreviewScale)
        filter.setValue(radius, forKey: kCIInputRadiusKey)
        guard let output = filter.outputImage?.cropped(to: input.extent) else { return nil }
        return blurContext.createCGImage(output, from: input.extent)
    }

    /// Called from MainFlutterWindow.awakeFromNib in place of using the
    /// FlutterViewController as the window's content directly.
    static func wrap(_ flutter: NSViewController) -> NSViewController {
        guard #available(macOS 11, *) else { return flutter }
        do {
            guard try MdBridge.shared.localOption("md-native-shell") != "N" else { return flutter }
            return MdShellController(flutter)
        } catch {
            NSLog("MyDesk native shell unavailable: %@", String(describing: error))
            return flutter
        }
    }

    private init(_ flutter: NSViewController) {
        self.flutter = flutter
        flutterBackground = (flutter as? FlutterViewController)?.backgroundColor
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        let root = MdShellRoot()
        root.controller = self
        view = root
        addChild(flutter)
        pageHost.isHidden = true
        root.addSubview(pageHost)
        for part in [sidebar, bar, barLine] as [NSView] {
            part.isHidden = true
            root.addSubview(part)
        }
        if let header = deviceHeader {
            header.isHidden = true
            root.addSubview(header)
        }
        root.addSubview(flutter.view)
        barLine.wantsLayer = true
        barLine.paletteBackground = MdShellStyle.divider
        sidebar.shell = self
        bar.shell = self
        layoutParts()
    }

    fileprivate func layoutParts() {
        let bounds = view.bounds
        func place(_ child: NSView, _ frame: NSRect) {
            if child.frame != frame { child.frame = frame }
        }
        guard on else {
            place(flutter.view, bounds)
            return
        }
        if full {
            place(flutter.view, bounds)
            place(pageHost, bounds)
            return
        }
        let side: CGFloat
        let top: CGFloat
        if #available(macOS 11, *), let header = deviceHeader as? MdSwiftDevicesHeader, !header.isHidden {
            side = 0
            top = min(header.height(for: bounds.width), max(0, bounds.height - 1))
            place(header, NSRect(x: 0, y: 0, width: bounds.width, height: top))
        } else {
            side = min(MdShellStyle.sidebarWidth, max(0, bounds.width - 1))
            top = min(MdShellStyle.barHeight, max(0, bounds.height - 1))
            place(sidebar, NSRect(x: 0, y: 0, width: side, height: bounds.height))
            place(bar, NSRect(x: side, y: 0, width: bounds.width - side, height: max(0, top - 1)))
            place(barLine, NSRect(x: side, y: max(0, top - 1), width: bounds.width - side, height: min(1, top)))
        }
        let body = NSRect(x: side, y: top, width: bounds.width - side,
                          height: max(0, bounds.height - top))
        if dialogFull { sendInsets(NSRect(x: side, y: top, width: bounds.width, height: bounds.height)) }
        place(flutter.view, (incomingExpanded && blocked) || dialogFull ? bounds : body)
        place(pageHost, body)
    }

    /// Before the resize, so Dart has the inset when the full-size frame comes.
    private func sendInsets(_ insets: NSRect?) {
        guard sentInsets != insets else { return }
        sentInsets = insets
        let args: [String: Any]? = insets.map {
            ["left": $0.minX, "top": $0.minY, "width": $0.width, "height": $0.height]
        }
        channel?.invokeMethod("shellInsets", arguments: args)
    }

    /// Clicks over a native page go to it, not to the transparent Flutter
    /// view above, unless a Flutter dialog/popover (and its barrier) is up.
    fileprivate var passThrough: Bool { on && !pageHost.isHidden && !blocked }

    func update(_ state: [String: Any]?, channel: FlutterMethodChannel) -> Bool {
        self.channel = channel
        if state?["bootstrapRelease"] as? Bool == true {
            // A deferred render must not hide Flutter after recovery.
            failed = true
            stopNativeCore()
            return apply([:])
        }
        guard let state = state, let enable = state["on"] as? Bool else {
            stopNativeCore()
            apply([:])
            return false
        }
        if enable {
            guard !failed, view.window != nil, flutter.view.superview === view,
                  view.bounds.width > MdShellStyle.sidebarWidth,
                  view.bounds.height > MdShellStyle.barHeight else {
                stopNativeCore(fallingBack: "native shell layout unavailable")
                apply([:])
                return false
            }
        }
        if nativeCore != nil || (enable && (state["nativeCore"] != nil || MdNativeCore.hasPresentation(state))) {
            return updateNativeCore(state)
        }
        if MdPressGuard.hold(self, { [weak self] in
            guard let self = self, self.nativeCore == nil else { return }
            _ = self.update(state, channel: channel)
        }) { return true }
        let start = CACurrentMediaTime()
        defer { MdPressGuard.logSlow("shell", since: start) }
        return apply(state)
    }

    private func updateNativeCore(_ state: [String: Any]) -> Bool {
        let core = nativeCore ?? MdNativeCore(refresh: { [weak self] in self?.refreshNativeCore() },
                                              dispatch: { [weak self] type, id, revision in
            guard let self = self, self.canNavigateNativeCore else { return }
            self.send(type, id, revision)
        })
        nativeCore = core
        core.receive(state)
        if MdPressGuard.hold(self, { [weak self] in self?.refreshNativeCore() }) { return true }
        let start = CACurrentMediaTime()
        defer { MdPressGuard.logSlow("shell", since: start) }
        return core.applyLatest(apply)
    }

    private func refreshNativeCore() {
        guard let state = nativeCore?.raw, let channel = channel else { return }
        if !update(state, channel: channel) { channel.invokeMethod("shellFailed", arguments: nil) }
    }

    func stopNativeCore(fallingBack reason: String? = nil) { nativeCore?.close(fallingBack: reason) }

    private var canNavigateNativeCore: Bool { canUseNativePage() }

    private func canUseNativePage(setup: Bool = false) -> Bool {
        !full && !incomingExpanded && (setup || remoteSetupOverlay == nil) && canActOnPresentation
    }

    fileprivate func bridgeFailed(_ error: Error) {
        guard !failed else { return }
        let reason = "SwiftUI peer bridge failed"
        NSLog("MyDesk native page failed: %@", nativeCore == nil ? String(describing: error) : reason)
        failed = true
        stopNativeCore(fallingBack: reason)
        apply([:])
        channel?.invokeMethod("shellFailed", arguments: nil)
    }

    @discardableResult
    private func apply(_ state: [String: Any]) -> Bool {
        let enable = state["on"] as? Bool == true
        bootstrapDevices = enable && state["bootstrapDevices"] as? Bool == true
        updateToolbar(enabled: enable)
        let cover = enable ? state["full"] as? [String: Any] : nil
        if cover != nil { clearAssistCode() }
        let incoming = (cover?["kind"] as? String == "incoming") ? cover : nil
        let fullPage = incoming == nil ? cover : nil
        let nativePage = state["page"] as? [String: Any]
        let wasFull = full
        let banner = cover == nil || incoming != nil ? state["banner"] as? [String: Any] : nil
        let swiftIncoming = Self.swiftUIPages && enable && (incoming != nil || banner != nil) &&
            (incoming == nil || (incomingPage?.isHidden != false &&
                (nativePage != nil || (!wasFull && page != nil && !pageHost.isHidden))))
        let keepBackground = swiftIncoming && incoming != nil && nativePage == nil
        let nextBlocked = state["blocked"] as? Bool == true
        if !enable || cover != nil || nextBlocked { deviceGridConnect = nil }
        let incomingChanged = incomingExpanded != (incoming != nil)
        let animateIncoming = enable && on && !wasFull && !blocked && !nextBlocked
        let modalChanged = blocked != nextBlocked
        incomingExpanded = incoming != nil
        let dismissImmediately = !incomingExpanded && (fullPage != nil || !enable || nextBlocked)
        if dismissImmediately, incomingPage?.isHidden == false {
            transitionIncoming(false, animated: false)
        }
        if enable != on || (fullPage != nil) != full || (incomingChanged && !incomingExpanded) {
            if !incomingChanged && enable && on && (fullPage != nil) != full {
                view.wantsLayer = true
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.22
                fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                view.layer?.add(fade, forKey: "md-full")
            }
            on = enable
            full = fullPage != nil
            ([sidebar, bar, barLine] as [NSView]).forEach { $0.isHidden = !enable || full }
            if !enable || full { deviceHeader?.isHidden = true }
        }
        blocked = nextBlocked
        // Flutter's modal barrier only covers its own view: dim the native
        // parts the same way while a dialog is up.
        let dim = enable ? (state["dim"] as? Double ?? 0) : 0
        let nextDialogFull = enable && !full && dim > 0
        if nextDialogFull != dialogFull {
            dialogFull = nextDialogFull
            if !dialogFull { sendInsets(nil) }
            layoutParts()
        }
        // Over the whole window the dialog's own barrier dims the native parts.
        sidebar.dimLayer(dialogFull ? 0 : dim)
        bar.dimLayer(dialogFull ? 0 : dim)
        deviceHeader?.dimLayer(dialogFull ? 0 : dim)
        if let incoming = incoming, !swiftIncoming {
            if wasFull { _ = setPage(nil) }
            showIncoming(incoming, opening: incomingChanged, modalChanged: modalChanged)
        } else if !keepBackground {
            var pageState = fullPage ?? (enable ? nativePage : nil)
            if #available(macOS 11, *), Self.swiftUIPages,
               let kind = pageState?["kind"] as? String,
               kind == "portForward" || (state["uiStyle"] as? String ?? "gallery") == "gallery",
               ((kind == "allDevices" || kind == "favorites") && pageState?["swiftUI"] != nil) ||
               (kind == "assist" && pageState?["device"] is [String: Any] &&
                pageState?["partner"] is [String: Any] && pageState?["partnerOnly"] as? Bool != true) ||
               kind == "portForward",
               let title = MdSwiftDevicesHeader.title(state), !title.isEmpty {
                pageState?["deviceGridTitle"] = title
                if kind == "allDevices" {
                    pageState?["deviceGridBlocked"] = nextBlocked
                    pageState?["deviceGridWakes"] = state["deviceGridWakes"]
                    pageState?["deviceGridLocal"] = state["deviceGridLocal"]
                    pageState?["deviceGridTools"] = state["deviceGridTools"]
                    pageState?["deviceGridIncoming"] = state["deviceGridIncoming"] ?? (swiftIncoming ? banner : nil)
                    let tools = state["tools"] as? [[String: Any]] ?? []
                    pageState?["deviceGridAccount"] = MdSwiftDevicesHeader.accountAction(tools) != nil
                }
            }
            if !setPage(pageState) {
                apply([:])
                return false
            }
        }
        if !enable, let background = flutterBackground {
            (flutter as? FlutterViewController)?.backgroundColor = background
        }
        // Nothing Flutter on screen over a native page: take the transparent
        // view out so clicks, scrolling and cursors reach the native views.
        let hideFlutter = enable && ((incomingExpanded && !swiftIncoming) || !pageHost.isHidden) &&
            state["hideFlutter"] as? Bool == true
        if flutter.view.isHidden != hideFlutter {
            if hideFlutter, let window = view.window,
               let responder = window.firstResponder as? NSView, responder.isDescendant(of: flutter.view) {
                window.makeFirstResponder(nil)
            }
            flutter.view.isHidden = hideFlutter
            // A Flutter dialog or page is coming up: give it the keyboard
            // (Esc, Tab). flutter.view wraps the view that takes key events.
            if !hideFlutter, let window = view.window,
               let target = Self.keyView(in: flutter.view) {
                window.makeFirstResponder(target)
            }
        }
        if enable && !full && (!incomingExpanded || (swiftIncoming && !keepBackground)) {
            if let title = state["windowTitle"] as? String, let window = view.window,
               window.title != title {
                window.title = title
            }
            let home = pageUsesHomeLayout
            deviceHeader?.isHidden = !home
            ([sidebar, bar, barLine] as [NSView]).forEach { $0.isHidden = home }
            var chrome = state
            if swiftIncoming { chrome["banner"] = nil }
            if #available(macOS 11, *), home, let header = deviceHeader as? MdSwiftDevicesHeader {
                header.update(chrome, selected: page?.kind == "allDevices" ? "all" : page?.kind ?? "")
            } else {
                sidebar.update(chrome)
                bar.update(state["bar"] as? [String: Any] ?? [:], tools: state["tools"] as? [[String: Any]] ?? [],
                           bootstrapDeviceRevision: bootstrapDeviceRevision)
            }
            finishDeviceGridConnect()
        }
        layoutParts()
        if #available(macOS 11, *) {
            let inlineIncoming = pageUsesHomeLayout && page?.kind == "allDevices" && incoming == nil
            if swiftIncoming && !inlineIncoming {
                updateSwiftIncoming(banner, details: incoming,
                                    opening: incomingChanged && incomingExpanded, modalChanged: modalChanged)
            } else if swiftIncomingOverlay != nil {
                hideSwiftIncoming()
            }
            if remoteSetupOverlay != nil { validateRemoteSetup() }
        }
        if !swiftIncoming && incomingChanged && !dismissImmediately {
            transitionIncoming(incomingExpanded, animated: animateIncoming)
        }
        return true
    }

    private func updateToolbar(enabled: Bool) {
        guard #available(macOS 11, *), let window = view.window else { return }
        if !enabled {
            if let toolbar = shellToolbar, window.toolbar === toolbar {
                window.toolbar = nil
                window.toolbarStyle = .automatic
                window.titlebarSeparatorStyle = .automatic
            }
            return
        }
        guard window.toolbar == nil else { return }
        let toolbar = NSToolbar(identifier: "md-main")
        toolbar.allowsUserCustomization = false
        toolbar.showsBaselineSeparator = false
        window.toolbar = toolbar
        shellToolbar = toolbar
        if #available(macOS 26, *) { window.toolbarStyle = .unifiedCompact }
        else { window.toolbarStyle = .unified }
        window.titlebarSeparatorStyle = .none
    }

    private func showIncoming(_ state: [String: Any], opening: Bool, modalChanged: Bool) {
        if incomingPage == nil {
            let page = MdIncomingPage(frame: view.bounds)
            page.shell = self
            page.autoresizingMask = [.width, .height]
            page.isHidden = true
            incomingPage = page
        }
        guard let page = incomingPage else { return }
        if page.superview == nil || opening || modalChanged {
            view.addSubview(page, positioned: blocked ? .below : .above, relativeTo: flutter.view)
        }
        if let flutter = flutter as? FlutterViewController, flutter.backgroundColor != .clear {
            flutter.backgroundColor = .clear
        }
        page.update(state)
        if opening && !blocked, let window = view.window, let responder = window.firstResponder as? NSView,
           responder.isDescendant(of: pageHost) {
            window.makeFirstResponder(nil)
        }
    }

    fileprivate var incomingHitView: NSView? { incomingExpanded && !blocked ? incomingPage : nil }

    func updateIncomingTimers(_ args: [String: Any]?) {
        if let args = args, args[MdNativeCore.Presentation.incoming.key] != nil {
            nativeCore?.incomingTimers(args) { [weak self] revision, timers in
                guard let self = self else { return }
                if #available(macOS 11, *), let overlay = self.swiftIncomingOverlay as? MdSwiftIncomingOverlay {
                    guard overlay.coreRevision == revision else { return }
                } else if self.incomingPage?.coreRevision != revision { return }
                self.updateIncomingTimers(timers)
            }
            return
        }
        guard incomingExpanded, let title = args?["title"] as? String,
              let durations = args?["durations"] as? [String: String] else { return }
        if #available(macOS 11, *), let overlay = swiftIncomingOverlay as? MdSwiftIncomingOverlay {
            overlay.updateTimers(durations)
            return
        }
        incomingPage?.updateTimers(title, durations: durations)
    }

    private func transitionIncoming(_ expanded: Bool, animated: Bool) {
        guard let incoming = incomingPage, let layer = incoming.layer else { return }
        let key = "md-incoming"
        let scale: CGFloat = 0.96
        let opacity = incoming.isHidden ? 0 : layer.presentation()?.opacity ?? Float(incoming.alphaValue)
        let currentScale = layer.presentation()?.value(forKeyPath: "transform.scale") as? CGFloat
        let zoom = opacity == 0 ? scale : currentScale ?? 1
        layer.removeAnimation(forKey: key)
        incoming.alphaValue = expanded ? 1 : 0
        incoming.isHidden = false
        if expanded {
            incoming.layoutSubtreeIfNeeded()
            incoming.resetScroll()
        }
        incoming.setAccessibilityHidden(!expanded)
        ([pageHost, sidebar, bar, barLine] as [NSView]).forEach { $0.setAccessibilityHidden(expanded) }
        deviceHeader?.setAccessibilityHidden(expanded)

        let settle = { [weak self, weak incoming] in
            guard let self = self, let incoming = incoming, self.incomingExpanded == expanded,
                  incoming.layer?.animation(forKey: key) == nil else { return }
            if expanded {
                self.page?.removeFromSuperview()
                self.pageHost.isHidden = true
                ([self.sidebar, self.bar, self.barLine] as [NSView]).forEach { $0.isHidden = true }
                self.deviceHeader?.isHidden = true
            } else {
                incoming.isHidden = true
            }
        }
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            settle()
            return
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = opacity
        fade.toValue = expanded ? 1 : 0
        let resize = CABasicAnimation(keyPath: "transform.scale")
        resize.fromValue = zoom
        resize.toValue = expanded ? 1 : scale
        let group = CAAnimationGroup()
        group.animations = [fade, resize]
        group.duration = 0.24
        fade.duration = group.duration
        resize.duration = group.duration
        group.timingFunction = CAMediaTimingFunction(name: expanded ? .easeOut : .easeInEaseOut)
        CATransaction.begin()
        CATransaction.setCompletionBlock(settle)
        layer.add(group, forKey: key)
        CATransaction.commit()
    }

    private var bootstrapDeviceRevision: Int?
    private var bootstrapDevices = false

    private var pageUsesHomeLayout: Bool {
        if #available(macOS 11, *) { return (page as? MdSwiftPage)?.usesHomeLayout == true }
        return false
    }

    private func clearAssistCode() {
        if let assist = page as? MdAssistPage, nativeCore != nil || assist.isBootstrap {
            assist.clearCode()
        } else if #available(macOS 11, *), let assist = page as? MdSwiftPage, assist.kind == "assist" {
            assist.clearAssistCode()
        }
    }

    private func setPage(_ state: [String: Any]?) -> Bool {
        bootstrapDeviceRevision = state?["bootstrapDeviceRevision"] as? Int
        guard let state = state else {
            clearAssistCode()
            if #available(macOS 11, *), page is MdSwiftPage || page is MdSwiftLockPage {
                page?.removeFromSuperview()
                page = nil
            }
            pageHost.isHidden = true
            return true
        }
        guard let kind = state["kind"] as? String else { return false }
        let home = Self.swiftUIPages && state["deviceGridTitle"] != nil
        let swiftUI = home || (Self.swiftUIPages && kind != "assist" && state["swiftUI"] != nil)
        var replace = page?.kind != kind
        if #available(macOS 11, *), MdSwiftPage.supports(kind) {
            replace = replace || swiftUI != (page is MdSwiftPage)
        }
        replace = replace || home != pageUsesHomeLayout
        if replace {
            let previous = page
            let made: MdNativePage
            if #available(macOS 11, *), swiftUI, MdSwiftPage.supports(kind) {
                guard let hosted = MdSwiftPage.make(kind, homeLayout: home), !hosted.subviews.isEmpty else { return false }
                made = hosted
            } else {
                previous?.removeFromSuperview()
                switch kind {
                case "device": made = MdDevicePage()
                case "favorites": made = MdFavoritesPage()
                case "assist": made = MdAssistPage()
                case "account": made = MdAccountPage()
                case "lock":
                    if #available(macOS 11, *), Self.swiftUIPages { made = MdSwiftLockPage() }
                    else { made = MdLockPage() }
                case "allDevices": made = MdAllDevicesPage()
                default: return false
                }
            }
            made.shell = self
            made.frame = pageHost.bounds
            made.autoresizingMask = [.width, .height]
            pageHost.addSubview(made)
            if #available(macOS 11, *), made is MdSwiftPage {
                previous?.removeFromSuperview()
            }
            page = made
        }
        // Flutter paints nothing over a native page, only dialogs/toasts.
        if let flutter = flutter as? FlutterViewController, flutter.backgroundColor != .clear {
            flutter.backgroundColor = .clear
        }
        if let page = page, page.superview == nil {
            page.frame = pageHost.bounds
            pageHost.addSubview(page)
        }
        if nativeCore != nil, kind == "allDevices", #available(macOS 11, *) {
            (page as? MdSwiftPage)?.state.allDevicesActions = allDevicesActions(state)
        }
        if nativeCore != nil, kind == "favorites", #available(macOS 11, *) {
            (page as? MdSwiftPage)?.state.favoritesActions = (state["nativeCoreRevision"] as? Int).map {
                ($0, favoritesActions($0))
            }
        }
        page?.update(state)
        pageHost.isHidden = false
        return true
    }

    /// The first view under [root] that takes the keyboard (FlutterView).
    private static func keyView(in root: NSView) -> NSView? {
        if root.acceptsFirstResponder { return root }
        for sub in root.subviews {
            if let found = keyView(in: sub) { return found }
        }
        return nil
    }

    fileprivate func allDevicesActions(_ state: [String: Any])
        -> (revision: Int, send: (String, Any?) -> Void)? {
        guard nativeCore != nil, let revision = state["nativeCoreRevision"] as? Int else { return nil }
        return (revision, { [weak self] id, value in
            guard let self = self, self.canNavigateNativeCore else { return }
            self.nativeCore?.activateAllDevices(id, value: value, revision: revision) { [weak self] action, event in
                guard let self = self, self.canNavigateNativeCore else { return }
                self.send("nativeCoreAllDevicesAction", action, event)
            }
        })
    }

    fileprivate func favoritesActions(_ revision: Int) -> (String, Any?) -> Void {
        { [weak self] id, value in
            guard let self = self, self.canNavigateNativeCore else { return }
            self.nativeCore?.activateFavorites(id, value: value, revision: revision) { [weak self] action, event in
                guard let self = self, self.canNavigateNativeCore else { return }
                self.send("nativeCoreFavoritesAction", action, event)
            }
        }
    }

    fileprivate func sendDartFavorites(from source: MdNativePage, _ id: String, _ value: Any?) {
        if let nativeCore = nativeCore {
            guard page === source, canNavigateNativeCore, nativeCore.acceptsDartFavorites else { return }
            send("nativeCoreFavoritesFallback", id, value)
        } else {
            send("page", id, value)
        }
    }

    fileprivate func sendBootstrapAllDevices(from source: MdNativePage, _ id: String, _ value: Any?) -> Bool {
        guard bootstrapDevices, source.kind == "allDevices" else { return false }
        if page === source, canNavigateNativeCore, id == "reloadLocal" || nativeCore?.ownsAllDevices != true {
            send("nativeCoreAllDevicesFallback", id, value)
        }
        return true
    }

    fileprivate func navigateHomeTab(_ id: String) {
        guard pageUsesHomeLayout, canNavigateNativeCore else { return }
        deviceGridConnect = nil
        send("homeNav", id)
    }

    fileprivate func sendPortForward(from source: MdNativePage, _ revision: Int, _ id: String, _ fields: [String: Any]) {
        guard page === source, !pageHost.isHidden, canNavigateNativeCore else { return }
        var value = fields
        value["revision"] = revision
        send("portForward", id, value)
    }

    fileprivate func showDeviceGridAccount() {
        guard #available(macOS 11, *), pageUsesHomeLayout, canNavigateNativeCore else { return }
        (deviceHeader as? MdSwiftDevicesHeader)?.showAccount()
    }

    fileprivate func runDeviceGridTool(_ id: String, _ value: Int?, revision: Int?) {
        guard pageUsesHomeLayout, canNavigateNativeCore else { return }
        deviceGridConnect = nil
        sendTopBar(id, value, revision: revision)
    }

    fileprivate func cancelDeviceGridConnect(from source: MdNativePage) {
        if page === source { deviceGridConnect = nil }
    }

    @available(macOS 11, *)
    fileprivate func canManageDeviceGridSessions(from source: MdNativePage) -> Bool {
        activeDeviceGrid(source) != nil
    }

    @available(macOS 11, *)
    fileprivate func openDeviceGridIncomingSessions(from source: MdNativePage) {
        guard let page = activeDeviceGrid(source),
              let banner = page.state.values["deviceGridIncoming"] as? [String: Any],
              banner["instance"] == nil else { return }
        deviceGridConnect = nil
        sendPresentation(.incoming, from: banner, "banner")
    }

    @available(macOS 11, *)
    fileprivate func disconnectDeviceGridIncoming(_ instance: String, ids: [Int], from source: MdNativePage) -> Bool {
        guard let page = activeDeviceGrid(source), channel != nil,
              let incoming = page.state.values["deviceGridIncoming"] as? [String: Any],
              incoming["instance"] as? String == instance, incoming["busy"] as? Bool != true else { return false }
        deviceGridConnect = nil
        send("deviceGridIncoming", "disconnect", ["instance": instance, "ids": ids])
        return true
    }

    fileprivate func requestDeviceAssistConnect(_ id: String) {
        guard pageUsesHomeLayout, canNavigateNativeCore, channel != nil, let page = page else { return }
        if #available(macOS 11, *), let assist = page as? MdSwiftPage, assist.kind == "assist" {
            assist.performDeviceGridConnect(id)
        } else {
            deviceGridConnect = (id, ObjectIdentifier(page))
            send("homeNav", "assist")
        }
    }

    fileprivate func requestDeviceGridTool(_ id: String, _ tool: MdDeviceGridTool, from source: MdNativePage) {
        guard #available(macOS 11, *), let grid = activeDeviceGrid(source),
              let row = grid.state.deviceGridRow(id), !row.isSelf, row.data["canConnect"] as? Bool == true,
              grid.state.hasDeviceGridTool(tool, for: id) else { return }
        sendDeviceGridAction("deviceGridTool", [id, tool.rawValue])
    }

    fileprivate func requestDeviceGridShare(_ id: String, action: MdDeviceGridShareAction, from source: MdNativePage) {
        guard #available(macOS 11, *), let grid = activeDeviceGrid(source),
              grid.state.deviceGridRow(id)?.isSelf == true,
              let share = grid.state.deviceGridShare(for: id), share.enabled, share.action == action else { return }
        sendDeviceGridAction("shareLocalDevice", [id, action.rawValue])
    }

    fileprivate func requestDeviceGridWake(_ id: String, from source: MdNativePage) {
        guard #available(macOS 11, *), let grid = activeDeviceGrid(source),
              grid.state.canWakeDeviceInGrid(id) else { return }
        sendDeviceGridAction("wakeDevice", id)
    }

    @available(macOS 11, *)
    private func activeDeviceGrid(_ source: MdNativePage) -> MdSwiftPage? {
        guard page === source, !pageHost.isHidden, canNavigateNativeCore, let grid = source as? MdSwiftPage,
              grid.kind == "allDevices", grid.usesHomeLayout else { return nil }
        return grid
    }

    private func sendDeviceGridAction(_ id: String, _ value: Any) {
        deviceGridConnect = nil
        send(bootstrapDevices ? "nativeCoreAllDevicesFallback" : "page", id, value)
    }

    private func finishDeviceGridConnect() {
        guard let request = deviceGridConnect, let next = page, !pageHost.isHidden,
              ObjectIdentifier(next) != request.from else { return }
        deviceGridConnect = nil
        DispatchQueue.main.async { [weak self, weak next] in
            guard let self = self, let next = next, self.page === next, self.canNavigateNativeCore else { return }
            if #available(macOS 11, *), let assist = next as? MdSwiftPage, assist.kind == "assist" {
                assist.performDeviceGridConnect(request.id)
            } else {
                (next as? MdAssistPage)?.performDeviceGridConnect(request.id)
            }
        }
    }

    fileprivate func sendAssistPage(from source: MdNativePage, revision: Int?, _ id: String,
                                    _ value: Any?, apply: (@MainActor @Sendable () -> Void)?) {
        var bootstrap = (source as? MdAssistPage)?.isBootstrap == true
        if #available(macOS 11, *), let assist = source as? MdSwiftPage {
            guard page === assist, canUseNativePage(setup: id == "setup") else { return }
            bootstrap = assist.state.values["bootstrapAssist"] as? Bool == true
        }
        if bootstrap {
            guard let revision = revision, page === source, canActOnPresentation,
                  !incomingExpanded else { return }
            if let apply = apply {
                apply()
            } else {
                var event: [String: Any] = ["revision": revision]
                if let value = value { event["value"] = value }
                send("nativeCoreAssistPageFallback", id, event)
            }
            return
        }
        guard let core = nativeCore else {
            if let apply = apply { apply() } else { send("page", id, value) }
            return
        }
        guard page === source, canUseNativePage(setup: id == "setup"), let revision = revision else { return }
        if core.ownsAssistPage {
            core.activateAssistPage(id, value: value, revision: revision) { [weak self, weak source] event in
                guard let self = self, let source = source, self.page === source,
                      self.canUseNativePage(setup: id == "setup") else { return }
                if let apply = apply { apply() } else { self.send("nativeCoreAssistPageAction", id, event) }
            }
        } else if core.acceptsDartAssistPage(revision) {
            if let apply = apply {
                apply()
            } else {
                var event: [String: Any] = ["revision": revision]
                if let value = value { event["value"] = value }
                send("nativeCoreAssistPageFallback", id, event)
            }
        }
    }

    func sendPresentation(_ surface: MdNativeCore.Presentation, from state: [String: Any],
                          _ id: String, _ value: Int? = nil) {
        if state["bootstrapIncoming"] as? Bool == true {
            guard canActOnPresentation, let revision = state["nativeCoreInputRevision"] as? Int else { return }
            var event = ["revision": revision]
            if let value = value { event["value"] = value }
            send("bootstrapIncoming", id, event)
            return
        }
        guard let core = nativeCore, let revision = state["nativeCoreInputRevision"] as? Int else {
            if surface == .notice { send("notice", id) }
            else if id == "banner" { send("banner") }
            else { send("page", id, value) }
            return
        }
        guard canActOnPresentation else { return }
        core.activatePresentation(surface, id: id, value: value, revision: revision,
                                  rust: state["nativeCoreRevision"] as? Int == revision) { [weak self] event in
            guard let self = self, self.canActOnPresentation else { return }
            self.send(surface.event, id, event)
        }
    }

    private var canActOnPresentation: Bool {
        guard on, !blocked, let window = view.window, window.contentViewController === self else { return false }
        if #available(macOS 11, *), window.childWindows?.contains(where: { $0 is MdSwiftRestartPanel }) == true {
            return false
        }
        return window.isVisible && window.attachedSheet == nil && NSApp.modalWindow == nil
    }

    @available(macOS 11, *)
    private var swiftLockPage: MdSwiftLockPage? {
        guard full, !pageHost.isHidden, canActOnPresentation else { return nil }
        return page as? MdSwiftLockPage
    }

    @available(macOS 11, *)
    fileprivate func unlockSwiftLock(from source: MdSwiftLockPage, state: [String: Any], pin: String?) {
        guard let pin = pin else {
            sendPresentation(.lock, from: state, "unlock")
            return
        }
        guard swiftLockPage === source else { return }
        guard let core = nativeCore, let revision = state["nativeCoreInputRevision"] as? Int else {
            send("page", "unlock", pin)
            return
        }
        core.activatePresentation(.lock, id: "unlock", value: nil, revision: revision,
                                  rust: state["nativeCoreRevision"] as? Int == revision) { [weak self, weak source] event in
            guard let self = self, let source = source, self.swiftLockPage === source else { return }
            // Only the action ID goes through the presentation check.
            var event = event
            event["value"] = pin
            self.send(MdNativeCore.Presentation.lock.event, "unlock", event)
        }
    }

    fileprivate func sendTopBar(_ id: String, _ value: Int? = nil, revision: Int?) {
        guard let revision = revision else {
            if id == "peerMenu" { send(id, nil, value) } else { send("tool", id, value) }
            return
        }
        guard canNavigateNativeCore else { return }
        nativeCore?.activatePresentation(.topBar, id: id, value: value, revision: revision,
                                         rust: true) { [weak self] reply in
            guard let self = self, self.canNavigateNativeCore, let window = self.view.window else { return }
            var event = reply
            if let copy = event.removeValue(forKey: "copyPeerId") as? [String: String],
               id == "peerMenu", let text = copy["text"], !text.isEmpty,
               let copied = copy["copied"], let failed = copy["failed"] {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                let ok = pasteboard.setString(text, forType: .string)
                MdToast.show(ok ? copied : failed, seconds: 3, on: window)
                return
            }
            self.send(MdNativeCore.Presentation.topBar.event, id, event)
        }
    }

    fileprivate func sendBootstrapDevice(_ revision: Int, _ id: String, _ value: Any?) {
        guard revision == bootstrapDeviceRevision, canNavigateNativeCore else { return }
        var event: [String: Any] = ["revision": revision]
        if let value = value { event["value"] = value }
        send("bootstrapDevice", id, event)
    }

    fileprivate func send(_ type: String, _ id: String? = nil, _ value: Any? = nil) {
        guard !blocked else { return }
        if let nativeCore = nativeCore, let id = id {
            if type == "nav", id == "assist" || id == "favorites",
               nativeCore.activate(id, allowed: canNavigateNativeCore) { return }
            if (type == "toggle" && id == "devices") || (type == "nav" && (id == "all" || id.hasPrefix("device:"))),
               nativeCore.activateDevices(id, allowed: canNavigateNativeCore) { return }
            if type == "page", page?.kind == "allDevices", nativeCore.ownsAllDevices,
               ["tip", "group", "open", "info", "connect", "menu"].contains(id) { return }
        }
        var args: [String: Any] = ["type": type]
        if let id = id { args["id"] = id }
        if let value = value { args["value"] = value }
        channel?.invokeMethod("shellEvent", arguments: args)
    }
}

private final class MdShellRoot: NSView {
    weak var controller: MdShellController?
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        controller?.layoutParts()
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        if #available(macOS 11, *), let hit = controller?.hitSwiftOverlay(local) { return hit }
        if let incoming = controller?.incomingHitView {
            return incoming.hitTest(local)
        }
        if let controller = controller, controller.passThrough {
            if controller.pageHost.frame.contains(local) {
                return controller.pageHost.hitTest(local)
            }
        }
        return super.hitTest(point)
    }
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        controller?.layoutParts()
    }
}

/// A black overlay on top of a shell part, matching Flutter's barrier.
private class MdDimmable: MdDragView {
    private let overlay = CALayer()
    func dimLayer(_ alpha: Double) {
        wantsLayer = true
        if overlay.superlayer == nil {
            overlay.backgroundColor = NSColor.black.cgColor
            overlay.zPosition = 1000
            layer?.addSublayer(overlay)
        }
        overlay.frame = bounds
        overlay.opacity = Float(alpha)
    }
    override func layout() {
        super.layout()
        if overlay.superlayer != nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            overlay.frame = bounds
            CATransaction.commit()
        }
    }
}

// MARK: - Sidebar

private final class MdShellSidebar: MdDimmable, MdShellSidebarPart {
    weak var shell: MdShellController?
    private let scroll = NSScrollView()
    private let list = MdFlippedView()
    private var cards: [NSView] = []
    private var signature = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        paletteBackground = MdShellStyle.sidebarBg
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = list
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(_ state: [String: Any]) {
        // Rebuild only when something shown changed.
        let parts: [Any] = [state["sections"] ?? [], state["banner"] ?? 0, state["notice"] ?? 0]
        let data = (try? JSONSerialization.data(withJSONObject: parts, options: [.sortedKeys])) ?? Data()
        let key = String(decoding: data, as: UTF8.self)
        guard key != signature else { return }
        signature = key
        cards.forEach { $0.removeFromSuperview() }
        cards = []
        if let banner = state["banner"] as? [String: Any] {
            cards.append(MdBannerCard(banner) { [weak self] in self?.shell?.sendPresentation(.incoming, from: banner, "banner") })
        }
        if let notice = state["notice"] as? [String: Any] {
            cards.append(MdNoticeCard(notice) { [weak self] id in self?.shell?.sendPresentation(.notice, from: notice, id) })
        }
        cards.forEach(addSubview)
        rebuildList(state["sections"] as? [[String: Any]] ?? [])
        needsLayout = true
    }

    private func rebuildList(_ sections: [[String: Any]]) {
        list.subviews.forEach { $0.removeFromSuperview() }
        var y: CGFloat = 0
        for section in sections {
            let id = section["id"] as? String ?? ""
            let open = section["open"] as? Bool ?? true
            let header = MdSectionRow(section, open: open)
            header.onClick = { [weak self] in self?.shell?.send("toggle", id) }
            header.frame = NSRect(x: 0, y: y, width: MdShellStyle.sidebarWidth, height: 36)
            list.addSubview(header)
            y += 36
            guard open else { continue }
            for item in section["items"] as? [[String: Any]] ?? [] {
                let row = MdItemRow(item)
                let itemId = item["id"] as? String ?? ""
                row.onClick = { [weak self] in self?.shell?.send("nav", itemId) }
                row.frame = NSRect(x: 0, y: y, width: MdShellStyle.sidebarWidth, height: 36)
                list.addSubview(row)
                y += 36
            }
        }
        list.frame = NSRect(x: 0, y: 0, width: MdShellStyle.sidebarWidth, height: y + 16)
    }

    override func layout() {
        super.layout()
        // UU: the first header sits right under the 52-high title area.
        var y = MdShellStyle.barHeight
        for card in cards {
            let height = (card as? MdCard)?.height(for: bounds.width - 20) ?? 60
            card.frame = NSRect(x: 10, y: y + 4, width: bounds.width - 20, height: height)
            y = card.frame.maxY + 4
        }
        scroll.frame = NSRect(x: 0, y: y, width: bounds.width, height: max(0, bounds.height - y))
    }
}

private final class MdFlippedView: MdPaletteView {
    override var isFlipped: Bool { true }
}

private final class MdSectionRow: MdHotView {
    private let chevron = NSImageView()

    init(_ section: [String: Any], open: Bool) {
        super.init(frame: .zero)
        let icon = NSImageView(frame: NSRect(x: 15, y: 8, width: 20, height: 20))
        icon.image = MdShellStyle.symbol(section["symbol"] as? String ?? "square", 15,
                                         fallback: section["fallback"] as? String)
        icon.contentTintColor = MdShellStyle.text
        addSubview(icon)
        let title = MdShellStyle.label(section["title"] as? String ?? "",
                                       .systemFont(ofSize: 14, weight: .medium), MdShellStyle.text)
        title.frame = NSRect(x: 42, y: 8, width: 163, height: 19)
        addSubview(title)
        chevron.frame = NSRect(x: 211, y: 11, width: 14, height: 14)
        chevron.image = MdShellStyle.symbol(open ? "chevron.up" : "chevron.down", 10, weight: .semibold)
        chevron.contentTintColor = MdShellStyle.text
        addSubview(chevron)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

private final class MdItemRow: MdHotView {
    private let selected: Bool
    private let background = MdPaletteView()

    init(_ item: [String: Any]) {
        selected = item["selected"] as? Bool == true
        super.init(frame: .zero)
        background.frame = NSRect(x: 8, y: 1, width: 224, height: 34)
        background.wantsLayer = true
        background.layer?.cornerRadius = 6
        addSubview(background)
        paint()
        onHover = { [weak self] _ in self?.paint() }

        let kind = item["kind"] as? String ?? "device"
        let online = item["online"] as? Bool == true
        if kind == "device", online {
            let dot = MdPaletteView(frame: NSRect(x: 29, y: 15, width: 6, height: 6))
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 3
            dot.paletteBackground = MdShellStyle.online
            addSubview(dot)
        }
        addSubview(Self.icon(item, kind: kind, online: online))

        let dimmed = item["dim"] as? Bool == true
        let label = MdShellStyle.label(item["label"] as? String ?? "",
                                       .systemFont(ofSize: 14, weight: dimmed ? .regular : .medium),
                                       dimmed ? MdShellStyle.textMuted : MdShellStyle.text)
        var right: CGFloat = 224
        if let count = item["badge"] as? Int, count > 0 {
            let badge = MdBadge(count)
            badge.toolTip = item["badgeTooltip"] as? String
            let size = badge.fittingSize
            badge.frame = NSRect(x: right - size.width, y: 9, width: size.width, height: 18)
            addSubview(badge)
            right = badge.frame.minX - 6
        }
        label.frame = NSRect(x: 70, y: 8, width: right - 70, height: 20)
        label.toolTip = item["tooltip"] as? String
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func paint() {
        let color: NSColor? = selected ? MdShellStyle.selected : (hovering ? MdShellStyle.hover : nil)
        background.paletteBackground = color
    }

    /// Keep the leading slot fixed; the compact badge is centered inside.
    private static func icon(_ item: [String: Any], kind: String, online: Bool) -> NSView {
        let frame = NSRect(x: 42, y: 7, width: 22, height: 22)
        if kind != "device" {
            let view = NSImageView(frame: frame)
            view.image = MdShellStyle.sidebarActionGlyph(kind, item: item)
            view.contentTintColor = MdPalette.accentText
            return view
        }
        let tile = MdPaletteView(frame: frame.insetBy(dx: 2, dy: 2))
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 4
        tile.paletteBackground = online ? MdShellStyle.accent : MdShellStyle.offlineTile
        let glyph = NSImageView(frame: NSRect(x: 3, y: 3, width: 12, height: 12))
        glyph.image = MdShellStyle.platformGlyph(item["symbol"] as? String ?? "desktopcomputer", size: 12)
        glyph.contentTintColor = .white
        tile.addSubview(glyph)
        return tile
    }

}

/// 「被控中」 count next to a device someone is controlling right now.
private final class MdBadge: MdPaletteView {
    private let stack: NSStackView

    init(_ count: Int) {
        let icon = NSImageView()
        icon.image = MdShellStyle.symbol("rectangle.on.rectangle", 9, weight: .semibold)
        icon.contentTintColor = MdPalette.accentText
        let text = MdShellStyle.label("\(count)", .systemFont(ofSize: 11, weight: .semibold), MdPalette.accentText)
        stack = NSStackView(views: [icon, text])
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 5, bottom: 0, right: 5)
        super.init(frame: .zero)
        wantsLayer = true
        paletteBackground = MdShellStyle.accentSoft
        layer?.cornerRadius = 9
        addSubview(stack)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var fittingSize: NSSize { NSSize(width: stack.fittingSize.width, height: 18) }
    override func layout() {
        super.layout()
        stack.frame = bounds
    }
}

private class MdCard: MdHotView {
    func height(for width: CGFloat) -> CGFloat { 60 }
}

/// 「本机被控中」 banner at the top of the sidebar; a click expands it.
private final class MdBannerCard: MdCard {
    private let gradient = CAGradientLayer()

    init(_ banner: [String: Any], onTap: @escaping () -> Void) {
        super.init(frame: .zero)
        onClick = onTap
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        gradient.colors = [MdPalette.rgb(0x2678F6).cgColor, MdPalette.rgb(0x5397FF).cgColor]
        gradient.startPoint = CGPoint(x: 0, y: 1)
        gradient.endPoint = CGPoint(x: 1, y: 0)
        layer?.addSublayer(gradient)
        let watermark = NSImageView()
        watermark.image = MdShellStyle.symbol("display", 44)
        watermark.contentTintColor = NSColor.white.withAlphaComponent(0.13)
        watermark.identifier = NSUserInterfaceItemIdentifier("mark")
        addSubview(watermark)
        let title = MdShellStyle.label(banner["title"] as? String ?? "", .systemFont(ofSize: 15.5, weight: .bold), .white)
        title.identifier = NSUserInterfaceItemIdentifier("title")
        addSubview(title)
        let subtitle = MdShellStyle.label(banner["subtitle"] as? String ?? "", .systemFont(ofSize: 11.5),
                                          NSColor.white.withAlphaComponent(0.92))
        subtitle.identifier = NSUserInterfaceItemIdentifier("subtitle")
        addSubview(subtitle)
        let expand = NSImageView()
        expand.image = MdShellStyle.symbol("arrow.up.left.and.arrow.down.right", 11, weight: .semibold)
        expand.contentTintColor = .white
        expand.identifier = NSUserInterfaceItemIdentifier("expand")
        addSubview(expand)
        toolTip = banner["tooltip"] as? String
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func height(for width: CGFloat) -> CGFloat { 72 }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        CATransaction.commit()
        for view in subviews {
            switch view.identifier?.rawValue {
            case "mark": view.frame = NSRect(x: bounds.width - 54, y: bounds.height - 42, width: 58, height: 50)
            case "title": view.frame = NSRect(x: 14, y: 16, width: bounds.width - 50, height: 20)
            case "subtitle": view.frame = NSRect(x: 14, y: 42, width: bounds.width - 28, height: 15)
            case "expand": view.frame = NSRect(x: bounds.width - 32, y: 8, width: 24, height: 24)
            default: break
            }
        }
    }
}

/// 「后台服务需要更新」 notice with 立即更新 / 稍后.
private final class MdNoticeCard: MdCard {
    private let title: NSTextField
    private let body: NSTextField
    private let icon = NSImageView()
    private var buttons: [NSView] = []

    init(_ notice: [String: Any], onTap: @escaping (String) -> Void) {
        title = MdShellStyle.label(notice["title"] as? String ?? "", .systemFont(ofSize: 13, weight: .semibold),
                                   NSColor(md: 0x6B4200))
        body = NSTextField(wrappingLabelWithString: notice["body"] as? String ?? "")
        body.font = .systemFont(ofSize: 11.5)
        body.textColor = NSColor(md: 0x8A6420)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        paletteBackground = NSColor(md: 0xFFF6E5)
        paletteBorder = NSColor(md: 0xF5DDB0)
        layer?.borderWidth = 1
        icon.image = MdShellStyle.symbol("arrow.down.circle", 13, weight: .semibold)
        icon.contentTintColor = NSColor(md: 0xB26B00)
        [icon, title, body].forEach(addSubview)
        let busy = notice["busy"] as? Bool == true
        for (id, primary) in [("reload", true), ("later", false)] {
            let label = notice[id] as? String ?? ""
            let button = MdPillButton(label, primary: primary, enabled: !busy)
            button.onClick = { onTap(id) }
            buttons.append(button)
            addSubview(button)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func resetCursorRects() {}

    override func height(for width: CGFloat) -> CGFloat {
        body.preferredMaxLayoutWidth = width - 24
        return 11 + 18 + 5 + ceil(body.fittingSize.height) + 9 + 26 + 10
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        icon.frame = NSRect(x: 12, y: 12, width: 16, height: 16)
        title.frame = NSRect(x: 33, y: 11, width: width - 45, height: 18)
        body.preferredMaxLayoutWidth = width - 24
        let bodyHeight = ceil(body.fittingSize.height)
        body.frame = NSRect(x: 12, y: 34, width: width - 24, height: bodyHeight)
        var x: CGFloat = 12
        for button in buttons {
            let size = button.fittingSize
            button.frame = NSRect(x: x, y: body.frame.maxY + 9, width: size.width, height: 26)
            x = button.frame.maxX + 6
        }
    }
}

private final class MdPillButton: MdHotView {
    private let text: NSTextField
    private let primary: Bool
    private let enabled: Bool

    init(_ label: String, primary: Bool, enabled: Bool) {
        self.primary = primary
        self.enabled = enabled
        text = MdShellStyle.label(label, .systemFont(ofSize: 12, weight: .semibold),
                                  primary ? .white : NSColor(md: 0x8A6420))
        text.alignment = .center
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 13
        addSubview(text)
        onHover = { [weak self] _ in self?.paint() }
        paint()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var fittingSize: NSSize { NSSize(width: ceil(text.fittingSize.width) + 22, height: 26) }

    override func layout() {
        super.layout()
        let height = text.fittingSize.height
        text.frame = NSRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
    }

    override func mouseUp(with event: NSEvent) {
        if enabled { super.mouseUp(with: event) }
    }

    override func resetCursorRects() {
        if enabled { super.resetCursorRects() }
    }

    private func paint() {
        let hot = hovering && enabled
        paletteBackground = primary
            ? MdPalette.color(hot ? 0xD98A12 : 0xE8992A, 0xF57C2C, alpha: enabled ? 1 : 0.5)
            : (hot ? MdPalette.hoverOverlay : nil)
    }
}

// MARK: - Top bar

private final class MdShellBar: MdDimmable {
    weak var shell: MdShellController?
    private let pill = MdStatusPill()
    private let title = MdShellStyle.label("", .systemFont(ofSize: 15, weight: .semibold), MdShellStyle.text)
    private let more = NSButton()
    private var peerMenu: [[String: Any]]?
    private var coreRevision: Int?
    private var bootstrapDeviceRevision: Int?
    private var lastStatus: String?
    private var lastStatusText = ""
    private let cluster = MdToolCluster()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        paletteBackground = MdPalette.surface
        more.bezelStyle = .recessed
        more.showsBorderOnlyWhileMouseInside = true
        more.imagePosition = .imageOnly
        more.image = Self.vertical(MdShellStyle.symbol("ellipsis", 14, weight: .bold))
        more.contentTintColor = MdShellStyle.textSecondary
        more.target = self
        more.action = #selector(openPeerMenu)
        pill.isHidden = true
        more.isHidden = true
        [pill, title, more, cluster].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func avatarDidLoad(_ key: String) { cluster.avatarDidLoad(key) }

    func update(_ bar: [String: Any], tools: [[String: Any]], bootstrapDeviceRevision: Int?) {
        coreRevision = bar["nativeCoreRevision"] as? Int
        self.bootstrapDeviceRevision = bootstrapDeviceRevision
        let status = bar["status"] as? String
        let statusText = bar["statusText"] as? String ?? ""
        let statusChanged = status != lastStatus || statusText != lastStatusText
        if statusChanged {
            lastStatus = status
            lastStatusText = statusText
            pill.isHidden = status == nil
            if let status = status {
                pill.set(online: status == "online", text: statusText)
            }
        }

        let nextTitle = bar["title"] as? String ?? ""
        let titleChanged = title.stringValue != nextTitle
        if titleChanged { title.stringValue = nextTitle }
        let color = bar["dim"] as? Bool == true ? MdShellStyle.textSecondary : MdShellStyle.text
        if title.textColor != color { title.textColor = color }

        peerMenu = bar["peerMenu"] as? [[String: Any]]
        let hideMore = peerMenu == nil
        let visibilityChanged = more.isHidden != hideMore
        if visibilityChanged { more.isHidden = hideMore }
        let tooltip = bar["peerMenuTooltip"] as? String
        if more.toolTip != tooltip { more.toolTip = tooltip }

        cluster.shell = shell
        cluster.coreRevision = coreRevision
        let width = cluster.fittingSize.width
        cluster.set(tools)
        if statusChanged || titleChanged || visibilityChanged || width != cluster.fittingSize.width {
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        // UU: pill 36 in (50×20 at y 16), title 11 after it, ⋮ after the
        // title; a page title alone starts 32 in.
        var x: CGFloat = pill.isHidden ? 32 : 36
        if !pill.isHidden {
            let width = pill.fittingSize.width
            pill.frame = NSRect(x: x, y: 16, width: width, height: 20)
            x = pill.frame.maxX + 11
        }
        let clusterWidth = cluster.fittingSize.width
        cluster.frame = NSRect(x: bounds.width - 7 - clusterWidth, y: 7, width: clusterWidth, height: 38)
        let maxTitle = cluster.frame.minX - 16 - x - (more.isHidden ? 0 : 34)
        let titleWidth = min(ceil(title.fittingSize.width), max(0, maxTitle))
        title.frame = NSRect(x: x, y: 15, width: titleWidth, height: 21)
        more.frame = NSRect(x: title.frame.maxX + 4, y: 13, width: 26, height: 26)
    }

    /// UU's ⋮: SF Symbols has only the horizontal ellipsis, so turn it.
    fileprivate static func vertical(_ image: NSImage?) -> NSImage? {
        guard let image = image else { return nil }
        let size = NSSize(width: image.size.height, height: image.size.width)
        let turned = NSImage(size: size, flipped: false) { rect in
            let transform = NSAffineTransform()
            transform.translateX(by: rect.width / 2, yBy: rect.height / 2)
            transform.rotate(byDegrees: 90)
            transform.concat()
            image.draw(in: NSRect(x: -image.size.width / 2, y: -image.size.height / 2,
                                  width: image.size.width, height: image.size.height))
            return true
        }
        turned.isTemplate = true
        return turned
    }

    @objc private func openPeerMenu() {
        guard let items = peerMenu, shell?.blocked == false else { return }
        let revision = coreRevision
        let bootstrap = bootstrapDeviceRevision
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.shell?.blocked == false, self.more.window != nil,
                  !self.more.isHiddenOrHasHiddenAncestor,
                  let chosen = MdNativeMenu.popUp(items, below: self.more, alignLeft: true) else { return }
            if revision == nil, let bootstrap = bootstrap {
                self.shell?.sendBootstrapDevice(bootstrap, "peerMenu", chosen)
            } else {
                self.shell?.sendTopBar("peerMenu", chosen, revision: revision)
            }
        }
    }
}

private final class MdStatusPill: MdPaletteView {
    private let dot = MdPaletteView()
    private let text = MdShellStyle.label("", .systemFont(ofSize: 12, weight: .medium), MdShellStyle.textMuted)
    private var online = false
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.paletteBackground = MdShellStyle.online
        [dot, text].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func set(online: Bool, text value: String) {
        self.online = online
        text.stringValue = value
        text.textColor = online ? .white : MdShellStyle.textMuted
        paletteBackground = (online ? MdPalette.statusOn : NSColor(md: 0xEAEAEA))
        dot.isHidden = !online
        needsLayout = true
    }

    override var fittingSize: NSSize {
        NSSize(width: ceil(text.fittingSize.width) + (online ? 30 : 26), height: 20)
    }

    override func layout() {
        super.layout()
        let height = text.fittingSize.height
        let left: CGFloat = online ? 20 : 13
        dot.frame = NSRect(x: 10, y: 7, width: 6, height: 6)
        text.frame = NSRect(x: left, y: (bounds.height - height) / 2, width: bounds.width - left - 10, height: height)
    }
}

/// UU Mac's toolbar group: SF Symbol buttons in a 38-high capsule, Liquid
/// Glass on macOS 26+ (NSGlassEffectView), a plain grey capsule before.
private final class MdToolCluster: NSView {
    weak var shell: MdShellController?
    var coreRevision: Int?
    private let surface: NSView
    private let content = MdFlippedView()
    private var buttons: [MdCircleToolButton] = []
    private var items: [[String: Any]] = []
    // UU: round hover/press spots inside the 38-high capsule.
    private static let button = NSSize(width: 32, height: 32)
    private static let gap: CGFloat = 12

    override init(frame: NSRect) {
        if let type = NSClassFromString("NSGlassEffectView") as? NSView.Type {
            surface = type.init(frame: .zero)
            surface.setValue(content, forKey: "contentView")
        } else {
            surface = content
            content.wantsLayer = true
            content.paletteBackground = NSColor(md: 0xF4F4F4)
            content.paletteBorder = NSColor(md: 0xE6E6E6)
            content.layer?.borderWidth = 1
        }
        super.init(frame: frame)
        addSubview(surface)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var fittingSize: NSSize {
        let n = CGFloat(items.count)
        return NSSize(width: n * Self.button.width + max(0, n - 1) * Self.gap + 6, height: 38)
    }

    func set(_ items: [[String: Any]]) {
        guard !NSArray(array: self.items).isEqual(to: items) else { return }
        self.items = items
        if buttons.count != items.count {
            buttons.forEach { $0.removeFromSuperview() }
            buttons = items.indices.map { index in
                let button = MdCircleToolButton(frame: .zero)
                button.target = self
                button.action = #selector(clicked(_:))
                button.tag = index
                content.addSubview(button)
                return button
            }
        }
        for (index, item) in items.enumerated() {
            let button = buttons[index]
            button.image = MdShellStyle.symbol(item["symbol"] as? String ?? "circle", 15,
                                               fallback: item["fallback"] as? String)
            if let image = shell?.image(item["avatar"] as? String) {
                button.image = Self.avatarIcon(image)
            }
            button.contentTintColor = MdShellStyle.textSecondary
            button.toolTip = item["tooltip"] as? String
            setBadge(on: button, item["badge"] as? Bool == true)
        }
        needsLayout = true
    }

    func avatarDidLoad(_ key: String) {
        for (index, item) in items.enumerated() where item["avatar"] as? String == key {
            guard let image = shell?.image(key) else { return }
            buttons[index].image = Self.avatarIcon(image)
        }
    }

    private static func avatarIcon(_ image: NSImage) -> NSImage {
        NSImage(size: NSSize(width: 22, height: 22), flipped: false) { rect in
            let scale = max(rect.width / image.size.width, rect.height / image.size.height)
            let width = image.size.width * scale
            let height = image.size.height * scale
            NSBezierPath(ovalIn: rect).addClip()
            image.draw(in: NSRect(x: rect.midX - width / 2, y: rect.midY - height / 2,
                                  width: width, height: height))
            return true
        }
    }

    override func layout() {
        super.layout()
        surface.frame = bounds
        if surface !== content {
            surface.setValue(bounds.height / 2, forKey: "cornerRadius")
        } else {
            content.layer?.cornerRadius = bounds.height / 2
            content.frame = bounds
        }
        let size = Self.button
        for (index, button) in buttons.enumerated() {
            button.frame = NSRect(x: 3 + CGFloat(index) * (size.width + Self.gap),
                                  y: ((bounds.height - size.height) / 2).rounded(),
                                  width: size.width, height: size.height)
        }
    }

    private func setBadge(on button: NSButton, _ shown: Bool) {
        let name = "md-badge"
        button.wantsLayer = true
        let existing = button.layer?.sublayers?.first { $0.name == name }
        if !shown {
            existing?.removeFromSuperlayer()
            return
        }
        guard existing == nil else { return }
        let dot = CALayer()
        dot.name = name
        dot.backgroundColor = MdPalette.rgb(0xE63E2A).cgColor
        dot.cornerRadius = 3.5
        dot.zPosition = 10
        // Top-right of the glyph. NSButton is flipped, and so is its layer.
        let top: CGFloat = 6
        dot.frame = NSRect(x: Self.button.width - 13,
                           y: button.isFlipped ? top : Self.button.height - top - 7, width: 7, height: 7)
        button.layer?.addSublayer(dot)
    }

    @objc private func clicked(_ sender: MdCircleToolButton) {
        guard sender.tag < items.count, shell?.blocked == false else { return }
        let item = items[sender.tag]
        let id = item["id"] as? String ?? ""
        let revision = coreRevision
        if let menu = item["menu"] as? [[String: Any]] {
            DispatchQueue.main.async { [weak self] in
                // UU keeps the dark spot while the button's menu is open.
                sender.held = true
                defer { sender.held = false }
                guard let chosen = MdNativeMenu.popUp(menu, below: sender, alignLeft: false) else { return }
                self?.shell?.sendTopBar(id, chosen, revision: revision)
            }
        } else {
            shell?.sendTopBar(id, revision: revision)
        }
    }
}

/// Toolbar capsule button: a borderless glyph with UU's round spot behind it,
/// black 6% on hover (BG_Hover) and 16% pressed or with its menu open
/// (color-view-mode-toolbar-pressed).
private final class MdCircleToolButton: NSButton {
    private var hovering = false { didSet { updateSpot() } }
    var held = false { didSet { updateSpot() } }
    override var isHighlighted: Bool { didSet { updateSpot() } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        title = ""
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        layer?.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    private func updateSpot() {
        let alpha: CGFloat = held || isHighlighted ? 0.16 : (hovering ? 0.06 : 0)
        layer?.backgroundColor = NSColor(white: 0, alpha: alpha).cgColor
    }
}

// MARK: - Native pages

private final class MdPageHost: MdPaletteView {
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        paletteBackground = MdPalette.surface
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

private class MdNativePage: MdPaletteView {
    weak var shell: MdShellController?
    var kind: String { "" }
    override var isFlipped: Bool { true }
    func update(_ state: [String: Any]) {}
    func send(_ id: String, _ value: Any? = nil) {
        if shell?.sendBootstrapAllDevices(from: self, id, value) != true {
            shell?.send("page", id, value)
        }
    }
}

/// 安全锁定 cover over the whole window: lock glyph, title, text, 解锁.
/// Drags anywhere move the window (there is no title bar view above it).
private final class MdLockPage: MdNativePage {
    override var kind: String { "lock" }
    private let circle = MdPaletteView()
    private let glyph = NSImageView()
    private let title = MdShellStyle.label("", .systemFont(ofSize: 18, weight: .semibold), MdShellStyle.text)
    private let desc = NSTextField(wrappingLabelWithString: "")
    private var button: MdFilledButton?
    private let spinner = NSProgressIndicator()
    private let error = MdShellStyle.label("", .systemFont(ofSize: 12), NSColor(md: 0xE63E2A))
    private var buttonText = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        paletteBackground = MdPalette.surface
        circle.wantsLayer = true
        circle.paletteBackground = MdShellStyle.accentSoft
        circle.layer?.cornerRadius = 32
        glyph.contentTintColor = MdPalette.accentText
        circle.addSubview(glyph)
        desc.font = .systemFont(ofSize: 12.5)
        desc.textColor = MdShellStyle.textSecondary
        desc.alignment = .center
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isHidden = true
        desc.isSelectable = false
        title.alignment = .center
        error.alignment = .center
        [circle, title, desc, error, spinner].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }

    override func update(_ state: [String: Any]) {
        glyph.image = MdShellStyle.symbol(state["symbol"] as? String ?? "lock.fill", 28, weight: .medium)
        title.stringValue = state["title"] as? String ?? ""
        desc.stringValue = state["desc"] as? String ?? ""
        let text = state["unlock"] as? String ?? ""
        if button == nil || text != buttonText {
            button?.removeFromSuperview()
            let made = MdFilledButton(text, height: 38, minWidth: 160, font: .systemFont(ofSize: 14, weight: .semibold),
                                      radius: 19)
            addSubview(made)
            button = made
            buttonText = text
        }
        let busy = state["busy"] as? Bool == true
        // Busy: a spinner in the button's place (system authentication or
        // the PIN sheet is up).
        button?.setEnabled(!busy) { [weak self] in
            self?.shell?.sendPresentation(.lock, from: state, "unlock")
        }
        button?.isHidden = busy
        spinner.isHidden = !busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        error.stringValue = state["error"] as? String ?? ""
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        desc.preferredMaxLayoutWidth = min(320, width - 40)
        let descSize = desc.fittingSize
        let titleHeight = ceil(title.fittingSize.height)
        // 64 circle, 18, title, 8, text, 24, 38 button, 30 error line.
        let total = 64 + 18 + titleHeight + 8 + ceil(descSize.height) + 24 + 38 + 30
        var y = max(44, (bounds.height - total) / 2)
        circle.frame = NSRect(x: (width - 64) / 2, y: y, width: 64, height: 64)
        glyph.frame = circle.bounds
        y += 64 + 18
        title.frame = NSRect(x: 20, y: y, width: width - 40, height: titleHeight)
        y += titleHeight + 8
        let descWidth = min(320, width - 40)
        desc.frame = NSRect(x: (width - descWidth) / 2, y: y, width: descWidth, height: ceil(descSize.height))
        y += ceil(descSize.height) + 24
        if let button = button {
            button.frame.origin = NSPoint(x: (width - button.frame.width) / 2, y: y)
            spinner.frame = NSRect(x: (width - 16) / 2, y: y + 11, width: 16, height: 16)
        }
        y += 38 + 12
        error.frame = NSRect(x: 20, y: y, width: width - 40, height: 16)
    }
}

/// Small rounded text button (被控详情: 断开远控 / 断开所有远控).
private final class MdPill: MdHotView {
    private let title: NSTextField
    private let rest: NSColor, hot: NSColor
    private var enabled = true

    init(_ text: String, rest: UInt32, hot: UInt32) {
        title = MdShellStyle.label(text, .systemFont(ofSize: 12.5, weight: .medium), MdShellStyle.text)
        self.rest = NSColor(md: rest)
        self.hot = NSColor(md: hot)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        title.alignment = .center
        addSubview(title)
        frame.size = NSSize(width: ceil(title.fittingSize.width) + 20, height: 26)
        paint()
        onHover = { [weak self] _ in self?.paint() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setEnabled(_ on: Bool, action: (() -> Void)?) {
        enabled = on
        onClick = on ? action : nil
        title.textColor = on ? MdShellStyle.text : MdShellStyle.textMuted
        window?.invalidateCursorRects(for: self)
        paint()
    }

    private func paint() {
        paletteBackground = (hovering && enabled ? hot : rest)
    }

    override func layout() {
        super.layout()
        let h = ceil(title.fittingSize.height)
        title.frame = NSRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
    }
}

/// 本机被控中, expanded over the whole window (UU): an inset bordered panel,
/// a blue hero with the timer, 收起 and 断开所有远控, then grey session cards.
/// Timers tick every second, so the cards are rebuilt only when the sessions
/// change; their duration labels are updated in place.
private final class MdIncomingPage: MdNativePage {
    override var kind: String { "incoming" }
    private static let inset: CGFloat = 5, gutter: CGFloat = 40, heroHeight: CGFloat = 140

    private let panel = MdFlippedView()
    private let hero = MdFlippedView()
    private let gradient = CAGradientLayer()
    private let watermark = NSImageView()
    private let title = MdShellStyle.label("", .monospacedDigitSystemFont(ofSize: 26, weight: .bold), .white)
    private let subtitle = MdShellStyle.label("", .systemFont(ofSize: 14, weight: .medium),
                                              NSColor.white.withAlphaComponent(0.95))
    private let collapse = MdHotView()
    private let collapseGlyph = NSImageView()
    private var disconnectAll: MdPill?
    private var disconnectAllText = ""
    private let scroll = NSScrollView()
    private let content = MdFlippedView()
    private var listContent = NSDictionary()
    private var durations: [(id: String, label: NSTextField)] = []
    private var timerDurations: [String: String] = [:]
    private var state: [String: Any] = [:]
    var coreRevision: Int? { state["nativeCoreInputRevision"] as? Int }
    private var builtWidth: CGFloat = -1

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        paletteBackground = MdPalette.surface
        panel.wantsLayer = true
        panel.paletteBackground = MdPalette.surface
        panel.layer?.borderWidth = 1
        panel.paletteBorder = NSColor(md: 0xEBEBEB)
        panel.layer?.cornerRadius = 6
        panel.layer?.masksToBounds = true
        addSubview(panel)
        hero.wantsLayer = true
        gradient.colors = [MdPalette.rgb(0x2678F6).cgColor, MdPalette.rgb(0x5397FF).cgColor]
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        hero.layer?.addSublayer(gradient)
        hero.layer?.masksToBounds = true
        watermark.image = MdShellStyle.symbol("display", 120, weight: .regular)
        watermark.contentTintColor = NSColor.white.withAlphaComponent(0.13)
        watermark.imageScaling = .scaleProportionallyUpOrDown
        hero.addSubview(watermark)
        hero.addSubview(title)
        hero.addSubview(subtitle)
        collapse.wantsLayer = true
        collapse.layer?.cornerRadius = 6
        collapseGlyph.image = MdShellStyle.symbol("arrow.down.right.and.arrow.up.left", 14, weight: .semibold)
        collapseGlyph.contentTintColor = .white
        collapse.addSubview(collapseGlyph)
        collapse.onHover = { [weak self] hot in
            self?.collapse.layer?.backgroundColor = hot ? NSColor.white.withAlphaComponent(0.18).cgColor : nil
        }
        hero.addSubview(collapse)
        panel.addSubview(hero)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = content
        panel.addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard shell?.incomingExpanded == true else { return nil }
        return super.hitTest(point)
    }

    func resetScroll() {
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func updateTimers(_ text: String, durations: [String: String]) {
        if title.stringValue != text { title.stringValue = text }
        timerDurations = durations
        for (id, label) in self.durations {
            if let value = durations[id], label.stringValue != value { label.stringValue = value }
        }
    }

    override func update(_ state: [String: Any]) {
        self.state = state
        timerDurations.removeAll()
        title.stringValue = state["title"] as? String ?? ""
        subtitle.stringValue = state["subtitle"] as? String ?? ""
        collapse.toolTip = state["collapse"] as? String
        collapse.onClick = { [weak self] in self?.shell?.sendPresentation(.incoming, from: state, "collapse") }
        let busy = state["busy"] as? Bool == true
        let allText = state["disconnectAll"] as? String ?? ""
        if allText != disconnectAllText {
            disconnectAll?.removeFromSuperview()
            disconnectAll = nil
            disconnectAllText = allText
            if !allText.isEmpty {
                let pill = MdPill(allText, rest: 0xFFFFFF, hot: 0xF2F5FA)
                hero.addSubview(pill)
                disconnectAll = pill
            }
        }
        disconnectAll?.setEnabled(!busy) { [weak self] in
            self?.shell?.sendPresentation(.incoming, from: state, "disconnectAll")
        }
        // Rebuild the list only when something other than the timers changed.
        var list = state
        ["title", "subtitle"].forEach { list.removeValue(forKey: $0) }
        let sessions = state["sessions"] as? [[String: Any]] ?? []
        list["sessions"] = sessions.map { row -> [String: Any] in
            var row = row
            row.removeValue(forKey: "duration")
            return row
        }
        if !listContent.isEqual(to: list) || durations.count != sessions.count {
            listContent = NSDictionary(dictionary: list)
            rebuildList()
        } else {
            for (entry, row) in zip(durations, sessions) {
                let text = row["duration"] as? String ?? ""
                if entry.label.stringValue != text { entry.label.stringValue = text }
            }
        }
        needsLayout = true
    }

    private func rebuildList() {
        let width = scroll.bounds.width
        guard width > 0 else { return }
        builtWidth = width
        content.subviews.forEach { $0.removeFromSuperview() }
        durations = []
        let gutter = Self.gutter, inner = width - 2 * gutter
        var y: CGFloat = 26
        let heading = MdShellStyle.label(state["heading"] as? String ?? "", .systemFont(ofSize: 14, weight: .semibold),
                                         MdShellStyle.text)
        heading.frame = NSRect(x: gutter, y: y, width: inner, height: 18)
        content.addSubview(heading)
        y += 18 + 12
        if let notice = state["notice"] as? String, !notice.isEmpty {
            let label = MdShellStyle.label(notice, .systemFont(ofSize: 12), MdShellStyle.textSecondary)
            label.frame = NSRect(x: gutter, y: y, width: inner, height: 16)
            content.addSubview(label)
            y += 16 + 12
        }
        let busy = state["busy"] as? Bool == true
        for row in state["sessions"] as? [[String: Any]] ?? [] {
            content.addSubview(card(row, frame: NSRect(x: gutter, y: y, width: inner, height: 82), busy: busy))
            y += 82 + 10
        }
        y += 18
        content.frame = NSRect(x: 0, y: 0, width: width, height: max(y, scroll.contentSize.height))
    }

    private func card(_ row: [String: Any], frame: NSRect, busy: Bool) -> NSView {
        let card = MdFlippedView(frame: frame)
        card.wantsLayer = true
        card.paletteBackground = NSColor(md: 0xF7F8FA)
        card.layer?.cornerRadius = 6
        card.layer?.borderWidth = 1
        card.paletteBorder = NSColor(md: 0xEDEFF2)
        let tile = NSView(frame: NSRect(x: 16, y: 21, width: 40, height: 40))
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 8
        tile.layer?.masksToBounds = true
        let tileGradient = CAGradientLayer()
        tileGradient.colors = [MdPalette.rgb(0x5397FF).cgColor, MdPalette.rgb(0x2678F6).cgColor]
        tileGradient.startPoint = CGPoint(x: 0, y: 1)
        tileGradient.endPoint = CGPoint(x: 1, y: 0)
        tileGradient.frame = tile.bounds
        tile.layer?.addSublayer(tileGradient)
        let glyph = NSImageView(frame: tile.bounds)
        glyph.image = MdShellStyle.symbol(row["symbol"] as? String ?? "desktopcomputer", 18, weight: .medium)
        glyph.contentTintColor = .white
        tile.addSubview(glyph)
        card.addSubview(tile)
        // Trailing: 断开远控 pill, or a hint when sessions are not listed.
        var right = frame.width - 16
        if let text = row["disconnect"] as? String, !text.isEmpty, let id = row["id"] as? Int {
            let pill = MdPill(text, rest: 0xEBEDF0, hot: 0xE1E4E8)
            let presentation = state
            pill.setEnabled(!busy) { [weak self] in
                self?.shell?.sendPresentation(.incoming, from: presentation, "disconnect", id)
            }
            pill.frame.origin = NSPoint(x: right - pill.frame.width, y: (82 - 26) / 2)
            card.addSubview(pill)
            right = pill.frame.minX - 12
        } else if let text = row["trailing"] as? String, !text.isEmpty {
            let label = MdShellStyle.label(text, .systemFont(ofSize: 12), MdShellStyle.textMuted)
            let w = min(ceil(label.fittingSize.width) + 2, frame.width / 2)
            label.frame = NSRect(x: right - w, y: 33, width: w, height: 16)
            card.addSubview(label)
            right = label.frame.minX - 12
        }
        let textX: CGFloat = 16 + 40 + 12, textWidth = max(0, right - textX)
        let name = MdShellStyle.label(row["title"] as? String ?? "", .systemFont(ofSize: 14, weight: .medium),
                                      MdShellStyle.text)
        name.frame = NSRect(x: textX, y: 20, width: textWidth, height: 18)
        card.addSubview(name)
        let kind = MdShellStyle.label(row["kind"] as? String ?? "", .systemFont(ofSize: 12), MdShellStyle.textSecondary)
        let kindWidth = min(ceil(kind.fittingSize.width) + 2, textWidth / 2)
        kind.frame = NSRect(x: textX, y: 44, width: kindWidth, height: 16)
        card.addSubview(kind)
        let bar = MdPaletteView(frame: NSRect(x: kind.frame.maxX + 8, y: 47, width: 1, height: 10))
        bar.wantsLayer = true
        bar.paletteBackground = NSColor(md: 0xD5D8DD)
        card.addSubview(bar)
        let id = String(row["id"] as? Int ?? -1)
        let duration = MdShellStyle.label(timerDurations[id] ?? row["duration"] as? String ?? "",
                                          .monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                                          MdShellStyle.textSecondary)
        duration.frame = NSRect(x: bar.frame.maxX + 8, y: 44, width: max(0, textX + textWidth - bar.frame.maxX - 8),
                                height: 16)
        card.addSubview(duration)
        durations.append((id, duration))
        return card
    }

    override func layout() {
        super.layout()
        let inset = Self.inset, top: CGFloat = 46
        panel.frame = NSRect(x: inset, y: top, width: max(0, bounds.width - 2 * inset),
                             height: max(0, bounds.height - top - inset))
        let width = panel.bounds.width, heroHeight = Self.heroHeight, gutter = Self.gutter
        hero.frame = NSRect(x: 0, y: 0, width: width, height: heroHeight)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = hero.bounds
        CATransaction.commit()
        // Big faint mark, cropped by the hero's bottom edge.
        watermark.frame = NSRect(x: width - 54 - 150, y: heroHeight + 26 - 150, width: 150, height: 150)
        let titleHeight = ceil(title.fittingSize.height), subHeight = ceil(subtitle.fittingSize.height)
        var y = (heroHeight - titleHeight - 10 - subHeight) / 2
        title.frame = NSRect(x: gutter, y: y, width: max(0, width - 2 * gutter), height: titleHeight)
        y += titleHeight + 10
        subtitle.frame = NSRect(x: gutter, y: y, width: max(0, width - 2 * gutter), height: subHeight)
        collapse.frame = NSRect(x: width - 12 - 28, y: 10, width: 28, height: 28)
        collapseGlyph.frame = collapse.bounds
        if let pill = disconnectAll {
            pill.frame.origin = NSPoint(x: width - gutter - pill.frame.width, y: heroHeight - 38 - 26)
        }
        scroll.frame = NSRect(x: 0, y: heroHeight, width: width, height: max(0, panel.bounds.height - heroHeight))
        if builtWidth != scroll.bounds.width { rebuildList() }
    }
}

/// A vertically scrolling page whose content is rebuilt from the state.
private class MdScrollPage: MdNativePage {
    let scroll = NSScrollView()
    let content = MdFlippedView()
    fileprivate private(set) var state: [String: Any]?
    private var builtWidth: CGFloat = -1

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = content
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func update(_ state: [String: Any]) {
        if let previous = self.state, NSDictionary(dictionary: previous).isEqual(to: state) { return }
        self.state = state
        rebuild()
    }

    func imageDidLoad(_ key: String) {
        let hero = state?["hero"] as? [String: Any]
        if hero?["wallpaper"] as? String == key || state?["avatar"] as? String == key { rebuild() }
    }

    fileprivate func rebuild() {
        guard bounds.width > 0 else { return }
        builtWidth = bounds.width
        content.subviews.forEach { $0.removeFromSuperview() }
        let height = build(state ?? [:], width: bounds.width)
        content.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(height, scroll.contentSize.height))
    }

    /// Adds the page's views to [content]; returns the content height.
    func build(_ state: [String: Any], width: CGFloat) -> CGFloat { 0 }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        if builtWidth != bounds.width { rebuild() }
    }
}

/// A rounded card with hover (UU: FBFBFB, 1 pt EFEFEF border, radius 8).
private class MdCardView: MdHotView {
    var hoverColor: NSColor? = NSColor(md: 0xF5F5F5) { didSet { paint() } }
    var restColor = NSColor(md: 0xFBFBFB) { didSet { paint() } }
    var onDoubleClick: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        paletteBorder = NSColor(md: 0xEFEFEF)
        paint()
        onHover = { [weak self] _ in self?.paint() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func paint() {
        let hot = hovering && hoverColor != nil
        paletteBackground = (hot ? hoverColor! : restColor)
    }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        guard let double = onDoubleClick else {
            if event.clickCount == 1 { onClick?() }
            return
        }
        // A single click acts at once (no waiting out the double-click
        // interval); the second click of a double click, which may land on
        // the page the first one opened, connects instead.
        guard event.clickCount == 1 else { return }
        onClick?()
        MdDoubleClickFollow.arm(double)
    }
}

/// Borderless 26×26 icon button with a hover pill.
private final class MdIconButton: MdHotView {
    private let image = NSImageView()

    init(symbol: String, size: CGFloat, tint: NSColor, tooltip: String? = nil) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        image.image = MdShellStyle.symbol(symbol, size)
        image.contentTintColor = tint
        addSubview(image)
        toolTip = tooltip
        onHover = { [weak self] hot in
            self?.paletteBackground = hot ? MdPalette.hoverOverlay : nil
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        image.frame = bounds
    }
}

private final class MdDeviceCards: NSView {
    private static let pitch: CGFloat = 64
    private weak var clip: NSClipView?
    private let count: Int
    private let makeCard: (Int) -> NSView?
    private var cards: [Int: NSView] = [:]

    init(x: CGFloat, y: CGFloat, width: CGFloat, count: Int, clip: NSClipView,
         makeCard: @escaping (Int) -> NSView?) {
        self.clip = clip
        self.count = count
        self.makeCard = makeCard
        super.init(frame: NSRect(x: x, y: y, width: width, height: CGFloat(count) * Self.pitch))
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(updateVisible(_:)),
                                                   name: name, object: clip)
        }
    }

    required init?(coder: NSCoder) { return nil }
    override var isFlipped: Bool { true }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        updateVisible(nil)
    }

    @objc private func updateVisible(_ notification: NSNotification?) {
        guard superview != nil, let clip = clip else { return }
        let rect = convert(clip.bounds, from: clip).insetBy(dx: 0, dy: -Self.pitch * 2)
        let first = max(0, min(count, Int(floor(rect.minY / Self.pitch))))
        let end = max(first, min(count, Int(ceil(rect.maxY / Self.pitch))))
        let visible = first..<end
        for index in cards.keys.filter({ !visible.contains($0) }) {
            cards.removeValue(forKey: index)?.removeFromSuperview()
        }
        for index in visible where cards[index] == nil {
            guard let card = makeCard(index) else { continue }
            card.frame.origin.y = CGFloat(index) * Self.pitch
            cards[index] = card
            addSubview(card)
        }
    }
}

/// 全部设备: UU Mac's grouped device list (电脑 / 手机/平板).
private final class MdAllDevicesPage: MdScrollPage {
    private typealias Actions = (String, Any?) -> Void
    override var kind: String { "allDevices" }

    override func build(_ state: [String: Any], width: CGFloat) -> CGFloat {
        let native = shell?.allDevicesActions(state)?.send
        let left: CGFloat = 40, cardWidth = width - 80
        var y: CGFloat = 24
        if let tip = state["tip"] as? [String: Any] {
            let card = tipCard(tip, width: cardWidth, native: native)
            card.frame.origin = NSPoint(x: left, y: y)
            content.addSubview(card)
            y = card.frame.maxY + 17
        }
        let groups = state["groups"] as? [[String: Any]] ?? []
        if groups.isEmpty, let empty = state["empty"] as? [String: Any] {
            let view = emptyView(empty, width: cardWidth)
            view.frame.origin = NSPoint(x: left, y: y + 60)
            content.addSubview(view)
            return view.frame.maxY + 28
        }
        for group in groups {
            let id = group["id"] as? String ?? ""
            let open = group["open"] as? Bool ?? true
            let header = groupHeader(group, open: open)
            header.frame = NSRect(x: left, y: y, width: 160, height: 24)
            header.onClick = native.map { send in { send("group", id) } }
                ?? { [weak self] in self?.send("group", id) }
            content.addSubview(header)
            y = header.frame.maxY + 12
            if open {
                let rows = group["rows"] as? [[String: Any]] ?? []
                let cards = MdDeviceCards(x: left, y: y, width: cardWidth, count: rows.count,
                                          clip: scroll.contentView) { [weak self] index in
                    self?.deviceRow(rows[index], width: cardWidth, native: native)
                }
                content.addSubview(cards)
                y = cards.frame.maxY
            }
            y += 4
        }
        return y + 24
    }

    private func tipCard(_ tip: [String: Any], width: CGFloat, native: Actions?) -> NSView {
        let card = MdCardView()
        card.hoverColor = nil
        let icon = NSImageView(frame: NSRect(x: 16, y: 15, width: 16, height: 16))
        icon.image = MdShellStyle.symbol("info.circle.fill", 14)
        icon.contentTintColor = MdPalette.accentText
        let title = MdShellStyle.label(tip["title"] as? String ?? "", .systemFont(ofSize: 14, weight: .semibold),
                                       MdShellStyle.text)
        title.frame = NSRect(x: 38, y: 14, width: width - 90, height: 19)
        let body = NSTextField(wrappingLabelWithString: tip["body"] as? String ?? "")
        body.font = .systemFont(ofSize: 12.5)
        body.textColor = MdShellStyle.textSecondary
        body.preferredMaxLayoutWidth = width - 90
        let bodyHeight = ceil(body.fittingSize.height)
        body.frame = NSRect(x: 38, y: 37, width: width - 90, height: bodyHeight)
        let close = MdIconButton(symbol: "xmark", size: 11, tint: MdShellStyle.textMuted,
                                 tooltip: tip["close"] as? String)
        close.frame = NSRect(x: width - 42, y: 11, width: 30, height: 24)
        close.onClick = native.map { send in { send("tip", nil) } } ?? { [weak self] in self?.send("tip") }
        [icon, title, body, close].forEach(card.addSubview)
        card.frame = NSRect(x: 0, y: 0, width: width, height: body.frame.maxY + 14)
        return card
    }

    private func groupHeader(_ group: [String: Any], open: Bool) -> MdHotView {
        let header = MdHotView()
        let chevron = NSImageView(frame: NSRect(x: 6, y: 5, width: 14, height: 14))
        chevron.image = MdShellStyle.symbol(open ? "chevron.down" : "chevron.right", 10, weight: .semibold)
        chevron.contentTintColor = NSColor(md: 0x747474)
        let label = MdShellStyle.label(group["label"] as? String ?? "", .systemFont(ofSize: 14, weight: .medium),
                                       MdShellStyle.text)
        label.sizeToFit()
        label.frame = NSRect(x: 30, y: 2, width: ceil(label.frame.width), height: 20)
        let count = MdShellStyle.label("\(group["count"] as? Int ?? 0)", .systemFont(ofSize: 14),
                                       MdShellStyle.textMuted)
        count.sizeToFit()
        count.frame = NSRect(x: label.frame.maxX + 6, y: 2, width: ceil(count.frame.width) + 2, height: 20)
        [chevron, label, count].forEach(header.addSubview)
        return header
    }

    private func deviceRow(_ row: [String: Any], width: CGFloat, native: Actions?) -> NSView {
        let card = MdCardView()
        card.frame = NSRect(x: 0, y: 0, width: width, height: 56)
        let id = row["id"] as? String ?? ""
        let isSelf = row["self"] as? Bool == true
        card.onClick = native.map { send in { send(isSelf ? "info" : "open", id) } }
            ?? { [weak self] in self?.send(isSelf ? "info" : "open", id) }
        if row["canConnect"] as? Bool == true {
            card.onDoubleClick = native.map { send in { send("followConnect", id) } }
                ?? { [weak self] in self?.send("connect", id) }
        }
        let tile = MdPaletteView(frame: NSRect(x: 16, y: 17, width: 22, height: 22))
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 5
        tile.paletteBackground = row["online"] as? Bool == true ? MdShellStyle.accent : MdShellStyle.offlineTile
        let glyph = NSImageView(frame: NSRect(x: 4, y: 4, width: 14, height: 14))
        glyph.image = MdShellStyle.platformGlyph(row["symbol"] as? String ?? "desktopcomputer", size: 14)
        glyph.contentTintColor = .white
        tile.addSubview(glyph)
        card.addSubview(tile)

        let info = MdIconButton(symbol: "info.circle", size: 16, tint: MdShellStyle.textSecondary,
                                tooltip: row["tooltip"] as? String)
        info.frame = NSRect(x: width - 68, y: 15, width: 26, height: 26)
        info.onClick = native.map { send in { send("info", id) } }
            ?? { [weak self] in self?.send("info", id) }
        card.addSubview(info)
        if !isSelf {
            let next = MdIconButton(symbol: "chevron.right", size: 11, tint: MdShellStyle.textMuted)
            next.frame = NSRect(x: width - 36, y: 15, width: 26, height: 26)
            next.onClick = native.map { send in { send("open", id) } }
                ?? { [weak self] in self?.send("open", id) }
            card.addSubview(next)
        }

        let name = MdShellStyle.label(row["name"] as? String ?? "", .systemFont(ofSize: 14, weight: .medium),
                                      MdShellStyle.text)
        var tagWidth: CGFloat = 0
        var tag: NSView?
        if let text = row["tag"] as? String {
            let label = MdShellStyle.label(text, .systemFont(ofSize: 11, weight: .medium), MdPalette.accentText)
            label.sizeToFit()
            let box = MdPaletteView(frame: NSRect(x: 0, y: 19, width: ceil(label.frame.width) + 12, height: 18))
            box.wantsLayer = true
            box.layer?.cornerRadius = 4
            box.paletteBackground = MdShellStyle.accentSoft
            label.frame = NSRect(x: 6, y: (18 - label.frame.height) / 2, width: ceil(label.frame.width) + 1,
                                 height: label.frame.height)
            box.addSubview(label)
            tag = box
            tagWidth = box.frame.width + 8
        }
        let maxName = width - 68 - 12 - 56 - tagWidth
        name.frame = NSRect(x: 46, y: 18, width: min(ceil(name.fittingSize.width), maxName), height: 20)
        card.addSubview(name)
        if let tag = tag {
            tag.frame.origin.x = name.frame.maxX + 8
            card.addSubview(tag)
        }
        return card
    }

    private func emptyView(_ empty: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 150))
        let icon = NSImageView(frame: NSRect(x: (width - 48) / 2, y: 0, width: 48, height: 48))
        icon.image = MdShellStyle.symbol(empty["symbol"] as? String ?? "macbook.and.iphone", 34,
                                         fallback: "desktopcomputer")
        icon.contentTintColor = MdShellStyle.textMuted
        let title = MdShellStyle.label(empty["title"] as? String ?? "", .systemFont(ofSize: 15, weight: .semibold),
                                       MdShellStyle.text)
        title.alignment = .center
        title.frame = NSRect(x: 0, y: 60, width: width, height: 20)
        let hint = NSTextField(wrappingLabelWithString: empty["hint"] as? String ?? "")
        hint.font = .systemFont(ofSize: 12.5)
        hint.textColor = MdShellStyle.textMuted
        hint.alignment = .center
        hint.preferredMaxLayoutWidth = min(width, 360)
        let hintSize = hint.fittingSize
        hint.frame = NSRect(x: (width - hintSize.width) / 2, y: 88, width: hintSize.width, height: hintSize.height)
        [icon, title, hint].forEach(view.addSubview)
        view.frame.size.height = hint.frame.maxY
        return view
    }
}

/// Outlined button (UU disconnect_btn_normal: white, C3C8D0 border; hover
/// F5F8FF with a D6EDFF border). Disabled while [onClick] is nil.
private final class MdOutlineButton: MdHotView {
    private let title: NSTextField

    init(_ text: String, height: CGFloat, minWidth: CGFloat = 0, enabled: Bool) {
        title = MdShellStyle.label(text, .systemFont(ofSize: 13),
                                   enabled ? MdShellStyle.text : MdShellStyle.textMuted)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        title.alignment = .center
        addSubview(title)
        let pad: CGFloat = height < 28 ? 8 : 12
        frame.size = NSSize(width: max(minWidth, ceil(title.fittingSize.width) + 2 * pad), height: height)
        paint()
        onHover = { [weak self] _ in self?.paint() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func paint() {
        let hot = hovering && onClick != nil
        paletteBackground = (hot ? NSColor(md: 0xF5F8FF) : MdPalette.surface)
        paletteBorder = NSColor(md: hot ? 0xD6EDFF : 0xC3C8D0)
    }

    override func layout() {
        super.layout()
        let h = ceil(title.fittingSize.height)
        title.frame = NSRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
    }
}

/// 设备详情: 「被控中」 panel, then UU Mac's 600×284 preview card (240
/// preview + 1 + 43 tool row).
private final class MdDevicePage: MdScrollPage {
    override var kind: String { "device" }
    private var sessionsOpen = false
    private var deviceId = ""
    private var heroHover = false
    private var wallpaperBlurKey: String?
    private weak var wallpaperBlurLayer: CALayer?
    private var clock: Timer?
    private var elapsed: [(label: NSTextField, since: Date, format: String)] = []

    deinit { clock?.invalidate() }

    override func send(_ id: String, _ value: Any? = nil) {
        if let revision = state?["bootstrapDeviceRevision"] as? Int {
            shell?.sendBootstrapDevice(revision, id, value)
        } else {
            super.send(id, value)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            clock?.invalidate()
            clock = nil
        } else {
            startClock()
        }
    }

    private func startClock() {
        guard clock == nil, window != nil, !elapsed.isEmpty else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }

    private func tick() {
        for item in elapsed {
            item.label.stringValue = Self.elapsedText(item.since, item.format)
        }
    }

    private static func elapsedText(_ since: Date, _ format: String) -> String {
        let total = max(0, Int(Date().timeIntervalSince(since)))
        let time = String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
        return format.replacingOccurrences(of: "{0}", with: time)
    }

    override func build(_ state: [String: Any], width: CGFloat) -> CGFloat {
        let id = state["id"] as? String ?? ""
        if id != deviceId {
            deviceId = id
            sessionsOpen = false
        }
        elapsed = []
        let cardWidth = min(600, width - 80)
        let left = floor((width - cardWidth) / 2)
        var y: CGFloat = 30
        if let sessions = state["sessions"] as? [String: Any] {
            let panel = sessionsPanel(sessions, width: cardWidth)
            panel.frame.origin = NSPoint(x: left, y: y)
            content.addSubview(panel)
            y = panel.frame.maxY + 14
        } else {
            sessionsOpen = false
        }
        let card = previewCard(state, width: cardWidth)
        card.frame.origin = NSPoint(x: left, y: y)
        content.addSubview(card)
        if elapsed.isEmpty {
            clock?.invalidate()
            clock = nil
        } else {
            startClock()
        }
        return card.frame.maxY + 28
    }

    // MARK: 被控中

    private func sessionsPanel(_ sessions: [String: Any], width: CGFloat) -> NSView {
        let blue = MdPalette.accentText
        let panel = MdFlippedView()
        panel.wantsLayer = true
        panel.paletteBackground = MdPalette.surface
        panel.layer?.cornerRadius = 8
        panel.layer?.borderWidth = 1
        panel.paletteBorder = NSColor(md: 0xD6EDFF)
        panel.layer?.masksToBounds = true

        let bar = MdHotView(frame: NSRect(x: 0, y: 0, width: width, height: 44))
        bar.wantsLayer = true
        bar.paletteBackground = NSColor(md: 0xDEF0FF)
        bar.onClick = { [weak self] in
            guard let self = self else { return }
            self.sessionsOpen.toggle()
            self.rebuild()
        }
        let icon = NSImageView(frame: NSRect(x: 16, y: 13, width: 18, height: 18))
        icon.image = MdShellStyle.symbol("display", 15, weight: .medium)
        icon.contentTintColor = blue
        let title = MdShellStyle.label(sessions["title"] as? String ?? "", .systemFont(ofSize: 16, weight: .bold), blue)
        title.frame = NSRect(x: 44, y: 12, width: ceil(title.fittingSize.width) + 1, height: 20)
        let line = MdPaletteView(frame: NSRect(x: title.frame.maxX + 12, y: 15, width: 1, height: 14))
        line.wantsLayer = true
        line.paletteBackground = MdPalette.color(0x3A7BFC, 0x8CB8FF, alpha: 0.30)
        let chevron = NSImageView(frame: NSRect(x: width - 12 - 26, y: 9, width: 26, height: 26))
        chevron.image = MdShellStyle.symbol(sessionsOpen ? "chevron.up" : "chevron.down", 12, weight: .semibold)
        chevron.contentTintColor = blue
        let busyAll = sessions["allBusy"] as? Bool == true
        let all = MdOutlineButton(sessions["all"] as? String ?? "", height: 24, enabled: !busyAll)
        if !busyAll { all.onClick = { [weak self] in self?.send("disconnectAll") } }
        all.frame.origin = NSPoint(x: chevron.frame.minX - 8 - all.frame.width, y: 10)
        let headline = MdShellStyle.label(sessions["headline"] as? String ?? "", .systemFont(ofSize: 14), blue)
        headline.frame = NSRect(x: line.frame.maxX + 12, y: 13, width: max(0, all.frame.minX - 12 - line.frame.maxX - 12),
                                height: 18)
        [icon, title, line, headline, all, chevron].forEach(bar.addSubview)
        panel.addSubview(bar)

        var y: CGFloat = 44
        if sessionsOpen {
            y += 6
            let format = sessions["elapsed"] as? String ?? "{0}"
            for group in sessions["groups"] as? [[String: Any]] ?? [] {
                let label = MdShellStyle.label(group["label"] as? String ?? "", .systemFont(ofSize: 12, weight: .medium),
                                               MdShellStyle.textMuted)
                label.frame = NSRect(x: 16, y: y + 6, width: width - 28, height: 16)
                panel.addSubview(label)
                y += 24
                for row in group["rows"] as? [[String: Any]] ?? [] {
                    let view = sessionRow(row, width: width - 28, format: format)
                    view.frame.origin = NSPoint(x: 16, y: y)
                    panel.addSubview(view)
                    y += 58
                }
            }
            y += 8
        }
        panel.frame = NSRect(x: 0, y: 0, width: width, height: y)
        return panel
    }

    private static func tag(_ text: String, filled: Bool) -> NSView {
        let label = MdShellStyle.label(text, .systemFont(ofSize: 11),
                                       filled ? MdPalette.accentText : MdShellStyle.textSecondary)
        let size = label.fittingSize
        let box = MdPaletteView(frame: NSRect(x: 0, y: 0, width: ceil(size.width) + 8, height: 18))
        box.wantsLayer = true
        box.layer?.cornerRadius = 2
        if filled {
            box.paletteBackground = MdShellStyle.accentSoft
        } else {
            box.layer?.borderWidth = 1
            box.paletteBorder = NSColor(md: 0xC9CDD4)
        }
        label.frame = NSRect(x: 4, y: (18 - ceil(size.height)) / 2, width: ceil(size.width), height: ceil(size.height))
        box.addSubview(label)
        return box
    }

    private func sessionRow(_ row: [String: Any], width: CGFloat, format: String) -> NSView {
        let view = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 58))
        let tile = MdPaletteView(frame: NSRect(x: 0, y: 9, width: 40, height: 40))
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 4
        tile.paletteBackground = MdShellStyle.accent
        let glyph = NSImageView(frame: NSRect(x: 8, y: 8, width: 24, height: 24))
        glyph.image = MdShellStyle.symbol(row["symbol"] as? String ?? "pc", 18, weight: .medium, fallback: "desktopcomputer")
        glyph.contentTintColor = .white
        tile.addSubview(glyph)
        view.addSubview(tile)

        let busy = row["busy"] as? Bool == true
        let button = MdOutlineButton(row["disconnect"] as? String ?? "", height: 28, minWidth: 80, enabled: !busy)
        let sessionId = row["id"] as? String ?? ""
        if !busy { button.onClick = { [weak self] in self?.send("disconnect", sessionId) } }
        button.frame.origin = NSPoint(x: width - button.frame.width, y: 15)
        view.addSubview(button)

        let textLeft: CGFloat = 52, textRight = button.frame.minX - 12
        let name = MdShellStyle.label(row["name"] as? String ?? "", .systemFont(ofSize: 15), MdShellStyle.text)
        var nameWidth = min(ceil(name.fittingSize.width) + 1, textRight - textLeft)
        var me: NSView?
        if let text = row["me"] as? String {
            let tag = Self.tag(text, filled: true)
            nameWidth = min(nameWidth, textRight - textLeft - tag.frame.width - 6)
            me = tag
        }
        name.frame = NSRect(x: textLeft, y: 9, width: max(0, nameWidth), height: 19)
        view.addSubview(name)
        if let me = me {
            me.frame.origin = NSPoint(x: name.frame.maxX + 6, y: 10)
            view.addSubview(me)
        }
        let type = Self.tag(row["type"] as? String ?? "", filled: false)
        type.frame.origin = NSPoint(x: textLeft, y: 32)
        view.addSubview(type)
        let since = Date(timeIntervalSince1970: (row["since"] as? Double ?? 0) / 1000)
        let time = MdShellStyle.label(Self.elapsedText(since, format),
                                      .monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                                      MdShellStyle.textSecondary)
        time.frame = NSRect(x: type.frame.maxX + 6, y: 32, width: max(0, textRight - type.frame.maxX - 6), height: 17)
        view.addSubview(time)
        elapsed.append((time, since, format))
        return view
    }

    // MARK: Preview card

    private func previewCard(_ state: [String: Any], width: CGFloat) -> NSView {
        let heroHeight = round(width / 2.5)
        let height = heroHeight + 1 + 43
        // Shadow on the outer view, rounded clipping on the inner one.
        let outer = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        outer.wantsLayer = true
        outer.shadow = {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.04)
            shadow.shadowBlurRadius = 10
            shadow.shadowOffset = NSSize(width: 0, height: -2)
            return shadow
        }()
        let card = MdFlippedView(frame: outer.bounds)
        card.wantsLayer = true
        card.paletteBackground = MdPalette.surface
        card.layer?.cornerRadius = 8
        card.layer?.borderWidth = 1
        card.paletteBorder = NSColor(md: 0xEBEBEB)
        card.layer?.masksToBounds = true
        outer.addSubview(card)

        let hero = heroView(state["hero"] as? [String: Any] ?? [:],
                            size: NSSize(width: width, height: heroHeight))
        card.addSubview(hero)
        let divider = MdPaletteView(frame: NSRect(x: 0, y: heroHeight, width: width, height: 1))
        divider.wantsLayer = true
        divider.paletteBackground = NSColor(md: 0xEBEBEB)
        card.addSubview(divider)
        let row = toolRow(state, width: width)
        row.frame.origin = NSPoint(x: 0, y: heroHeight + 1)
        card.addSubview(row)
        return outer
    }

    private func toolRow(_ state: [String: Any], width: CGFloat) -> NSView {
        let row = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 43))
        let tools = state["tools"] as? [[String: Any]] ?? []
        let gridWidth: CGFloat = 52
        let toolsWidth = width - gridWidth - 1 - CGFloat(max(0, tools.count - 1))
        let each = tools.isEmpty ? 0 : toolsWidth / CGFloat(tools.count)
        var x: CGFloat = 0
        func separator() {
            let sep = MdPaletteView(frame: NSRect(x: round(x), y: 12.5, width: 1, height: 18))
            sep.wantsLayer = true
            sep.paletteBackground = NSColor(md: 0xF0F0F0)
            row.addSubview(sep)
            x += 1
        }
        for (index, tool) in tools.enumerated() {
            if index > 0 { separator() }
            let enabled = tool["enabled"] as? Bool == true
            let name = tool["id"] as? String ?? ""
            let item = toolItem(symbol: tool["symbol"] as? String ?? "", label: tool["label"] as? String,
                                enabled: enabled)
            item.frame = NSRect(x: round(x), y: 0, width: round(x + each) - round(x), height: 43)
            if enabled { item.onClick = { [weak self] in self?.send("tool", name) } }
            row.addSubview(item)
            x += each
        }
        x = width - gridWidth - 1
        separator()
        let grid = toolItem(symbol: "square.grid.2x2", label: nil, enabled: true)
        grid.frame = NSRect(x: width - gridWidth, y: 0, width: gridWidth, height: 43)
        grid.toolTip = state["more"] as? String
        let moreMenu = state["moreMenu"] as? [[String: Any]] ?? []
        let bootstrap = state["bootstrapDeviceRevision"] as? Int
        grid.onClick = { [weak self, weak grid] in
            guard let self = self else { return }
            // 更多工具 as a native menu; the Flutter dialog only for 调整顺序.
            guard let grid = grid, !moreMenu.isEmpty else { self.send("more"); return }
            if let choice = MdNativeMenu.popUp(moreMenu, below: grid, alignLeft: false) {
                if let bootstrap = bootstrap {
                    self.shell?.sendBootstrapDevice(bootstrap, "moreMenu", choice)
                } else {
                    self.send("moreMenu", choice)
                }
            }
        }
        row.addSubview(grid)
        return row
    }

    private func toolItem(symbol: String, label text: String?, enabled: Bool) -> MdHotView {
        MdToolItem(symbol: symbol, label: text, enabled: enabled)
    }

    // MARK: Hero

    func wallpaperDidBlur(_ key: String, image: NSImage) {
        guard wallpaperBlurKey == key, let layer = wallpaperBlurLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = nil
        layer.contents = image
        layer.contentsGravity = .resizeAspectFill
        CATransaction.commit()
    }

    private func heroView(_ hero: [String: Any], size: NSSize) -> NSView {
        let view = MdHotView(frame: NSRect(origin: .zero, size: size))
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        let online = hero["online"] as? Bool == true
        let connected = hero["connected"] as? Bool == true
        let canWake = hero["canWake"] as? Bool == true
        let key = hero["wallpaper"] as? String
        let wallpaper = shell?.image(key)
        wallpaperBlurKey = key
        wallpaperBlurLayer = nil

        let background: CALayer
        if let wallpaper = wallpaper {
            background = CALayer()
            background.contents = wallpaper
            background.contentsGravity = .resizeAspectFill
        } else {
            background = Self.gradient(hero["platform"] as? String ?? "")
        }
        background.frame = view.bounds
        view.layer?.addSublayer(background)

        func overlay(_ color: NSColor) -> NSView {
            let layerView = MdPaletteView(frame: view.bounds)
            layerView.wantsLayer = true
            layerView.paletteBackground = color
            view.addSubview(layerView)
            return layerView
        }
        if !online { _ = overlay(MdPalette.wallpaperMask) }
        if !canWake && wallpaper == nil {
            let glyph = NSImageView(frame: NSRect(x: (size.width - 72) / 2, y: (size.height - 72) / 2, width: 72, height: 72))
            glyph.image = MdShellStyle.symbol(Self.platformSymbol(hero["platform"] as? String ?? ""), 52)
            glyph.contentTintColor = NSColor.white.withAlphaComponent(0.45)
            view.addSubview(glyph)
        }
        let blur = CALayer()
        if online, wallpaper != nil {
            wallpaperBlurLayer = blur
            blur.contents = shell?.blurredImage(key)
            blur.contentsGravity = .resizeAspectFill
            blur.frame = view.bounds
            view.layer?.insertSublayer(blur, above: background)
        }
        func setPreview(_ active: Bool) {
            guard wallpaper != nil else { return }
            let scale = active ? MdPalette.wallpaperPreviewScale : 1
            let transform = CGAffineTransform(scaleX: scale, y: scale)
            background.setAffineTransform(transform)
            blur.setAffineTransform(transform)
            blur.opacity = active ? 1 : 0
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        setPreview(online && (connected || heroHover))
        CATransaction.commit()

        if online && !connected {
            // Preserve the label's original motion; only the wallpaper is filtered.
            let hot = heroHover
            let enter = MdFlippedView()
            let text = MdShellStyle.label(hero["enter"] as? String ?? "", .systemFont(ofSize: 15, weight: .semibold), .white)
            let textSize = text.fittingSize
            text.frame = NSRect(x: 0, y: 0, width: ceil(textSize.width) + 1, height: ceil(textSize.height))
            let arrow = NSImageView(frame: NSRect(x: text.frame.maxX + 12, y: (text.frame.height - 18) / 2, width: 18, height: 18))
            arrow.image = MdShellStyle.symbol("arrow.right", 14, weight: .regular)
            arrow.contentTintColor = .white
            enter.addSubview(text)
            enter.addSubview(arrow)
            enter.wantsLayer = true
            enter.shadow = {
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
                shadow.shadowBlurRadius = 6
                return shadow
            }()
            let enterWidth = arrow.frame.maxX + 4
            let restY = size.height - 42 - text.frame.height / 2
            enter.frame = NSRect(x: (size.width - enterWidth) / 2, y: restY - (hot ? 3 : 0),
                                 width: enterWidth, height: text.frame.height)
            let arrowX = arrow.frame.origin.x
            if hot { arrow.frame.origin.x = arrowX + 4 }
            view.addSubview(enter)
            view.onHover = { [weak self] hot in
                self?.heroHover = hot
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.18)
                CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
                setPreview(hot)
                CATransaction.commit()
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    enter.animator().frame.origin.y = restY - (hot ? 3 : 0)
                    arrow.animator().frame.origin.x = arrowX + (hot ? 4 : 0)
                }
            }
            view.onClick = { [weak self] in self?.send("enter") }
        }
        if connected {
            let box = connectedOverlay(hero)
            box.frame.origin = NSPoint(x: (size.width - box.frame.width) / 2, y: (size.height - box.frame.height) / 2)
            view.addSubview(box)
        }
        if canWake {
            let busy = hero["waking"] as? Bool == true
            let power = MdPowerButton(busy: busy)
            power.frame = NSRect(x: (size.width - 72) / 2, y: (size.height - 72) / 2, width: 72, height: 72)
            power.toolTip = hero["powerTip"] as? String
            if !busy { power.onClick = { [weak self] in self?.send("wake") } }
            view.addSubview(power)
            let error = hero["captionError"] as? Bool == true
            let caption = MdShellStyle.label(hero["caption"] as? String ?? "", .systemFont(ofSize: 12),
                                             error ? NSColor(md: 0xB4232A) : MdShellStyle.textSecondary)
            caption.alignment = .center
            Self.align(caption, in: size, y: 0.78, inset: 32)
            view.addSubview(caption)
        }
        if hero["self"] as? Bool == true {
            let text = MdShellStyle.label(hero["selfText"] as? String ?? "", .systemFont(ofSize: 12), MdShellStyle.textMuted)
            text.alignment = .center
            Self.align(text, in: size, y: 0.62, inset: 16)
            view.addSubview(text)
        }
        return view
    }

    /// Flutter's Align(alignment: Alignment(0, y)) for a one-line label.
    private static func align(_ label: NSTextField, in size: NSSize, y: CGFloat, inset: CGFloat) {
        let height = ceil(label.fittingSize.height)
        label.frame = NSRect(x: inset, y: round((size.height - height) * (1 + y) / 2), width: size.width - 2 * inset,
                             height: height)
    }

    /// UU 4.50 desktop_connected: 80-pt glyph, caption, 124×30 button.
    private func connectedOverlay(_ hero: [String: Any]) -> NSView {
        let white = NSColor.white.withAlphaComponent(0.82)
        let box = MdFlippedView()
        let wifi = NSImageView(frame: NSRect(x: 0, y: 4, width: 80, height: 32))
        wifi.image = MdShellStyle.symbol("wifi", 26, weight: .semibold)
        wifi.contentTintColor = white
        let screen = NSView(frame: NSRect(x: 6, y: 34, width: 68, height: 40))
        screen.wantsLayer = true
        screen.layer?.borderWidth = 3
        screen.layer?.borderColor = white.cgColor
        screen.layer?.cornerRadius = 7
        let caption = MdShellStyle.label(hero["connectedText"] as? String ?? "", .systemFont(ofSize: 13),
                                         NSColor.white.withAlphaComponent(0.78))
        caption.alignment = .center
        let captionSize = caption.fittingSize
        let button = MdFilledButton(hero["showWindow"] as? String ?? "")
        button.onClick = { [weak self] in self?.send("showWindow") }
        let width = max(80, ceil(captionSize.width) + 2, button.frame.width)
        wifi.frame.origin.x = (width - 80) / 2
        screen.frame.origin.x = (width - 68) / 2
        caption.frame = NSRect(x: 0, y: 90, width: width, height: ceil(captionSize.height))
        button.frame.origin = NSPoint(x: (width - button.frame.width) / 2, y: caption.frame.maxY + 22)
        [wifi, screen, caption, button].forEach(box.addSubview)
        box.frame = NSRect(x: 0, y: 0, width: width, height: button.frame.maxY)
        return box
    }

    fileprivate static func platformSymbol(_ platform: String) -> String {
        switch platform {
        case "mac": return "laptopcomputer"
        case "mobile": return "iphone"
        case "linux": return "terminal"
        default: return "pc"
        }
    }

    /// No remote screenshot: a gradient near the system's default wallpaper.
    fileprivate static func gradient(_ platform: String) -> CAGradientLayer {
        let layer = CAGradientLayer()
        // Layer space is not flipped: y = 1 is the top.
        switch platform {
        case "mac":
            layer.colors = [0x2B5DD9, 0x5F8BF0, 0xF2A65A, 0xF7C98C, 0x3A66D8].map { MdPalette.rgb($0).cgColor }
            layer.locations = [0, 0.35, 0.62, 0.8, 1]
            layer.startPoint = CGPoint(x: 0, y: 1)
            layer.endPoint = CGPoint(x: 1, y: 0)
        case "mobile":
            layer.colors = [0xCFE0FA, 0xA9C4F0].map { MdPalette.rgb($0).cgColor }
            layer.startPoint = CGPoint(x: 0.5, y: 1)
            layer.endPoint = CGPoint(x: 0.5, y: 0)
        case "linux":
            layer.colors = [0x12343B, 0x1F6F78, 0x4FB3A9].map { MdPalette.rgb($0).cgColor }
            layer.startPoint = CGPoint(x: 0, y: 1)
            layer.endPoint = CGPoint(x: 1, y: 0)
        default:
            // Flutter RadialGradient(center (0.35, -0.1), radius 1.1).
            layer.type = .radial
            layer.colors = [0x3D7BFF, 0x1C3FBF, 0x0B1640, 0x070B1E].map { MdPalette.rgb($0).cgColor }
            layer.locations = [0, 0.35, 0.75, 1]
            layer.startPoint = CGPoint(x: 0.675, y: 0.55)
            // Radius 1.1 × the short side; the preview is always 2.5 : 1.
            layer.endPoint = CGPoint(x: 0.675 + 1.1 / 2.5, y: 0.55 + 1.1)
        }
        return layer
    }
}

/// A tool of the preview card's row: 20-pt icon, 6, label, centred.
private final class MdToolItem: MdHotView {
    private let icon = NSImageView()
    private let label: NSTextField?
    private let enabled: Bool

    init(symbol: String, label text: String?, enabled: Bool) {
        self.enabled = enabled
        label = text.map { MdShellStyle.label($0, .systemFont(ofSize: 14), MdShellStyle.textSecondary) }
        super.init(frame: .zero)
        wantsLayer = true
        icon.image = MdShellStyle.symbol(symbol, 15, fallback: "square")
        addSubview(icon)
        label.map(addSubview)
        paint()
        onHover = { [weak self] _ in self?.paint() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func paint() {
        let hot = enabled && hovering
        let color = !enabled ? MdShellStyle.offlineTile : hot ? MdShellStyle.text : MdShellStyle.textSecondary
        icon.contentTintColor = color
        label?.textColor = color
        paletteBackground = hot ? NSColor(md: 0xF8F8F8) : nil
    }

    override func layout() {
        super.layout()
        let iconSize: CGFloat = 20
        let labelWidth = label.map { max(0, min(ceil($0.fittingSize.width) + 1, bounds.width - iconSize - 6 - 8)) } ?? 0
        let total = iconSize + (label == nil ? 0 : 6 + labelWidth)
        let start = round((bounds.width - total) / 2)
        icon.frame = NSRect(x: start, y: (bounds.height - iconSize) / 2, width: iconSize, height: iconSize)
        label?.frame = NSRect(x: start + iconSize + 6, y: (bounds.height - 18) / 2, width: labelWidth, height: 18)
    }
}

/// Blue filled button (UU: 4-pt radius, accent / hover / pressed).
private final class MdFilledButton: MdHotView {
    private let title: NSTextField
    private var pressed = false

    private var enabled = true

    init(_ text: String, height: CGFloat = 30, minWidth: CGFloat = 124, padding: CGFloat = 16,
         font: NSFont = .systemFont(ofSize: 14), radius: CGFloat = 4) {
        title = MdShellStyle.label(text, font, .white)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = radius
        title.alignment = .center
        addSubview(title)
        frame.size = NSSize(width: max(minWidth, ceil(title.fittingSize.width) + 2 * padding), height: height)
        paint()
        onHover = { [weak self] _ in self?.paint() }
    }

    /// Disabled: pill grey with muted text, no clicks.
    func setEnabled(_ on: Bool, action: (() -> Void)?) {
        enabled = on
        onClick = on ? action : nil
        title.textColor = on ? .white : MdShellStyle.textMuted
        window?.invalidateCursorRects(for: self)
        paint()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func paint() {
        let color: UInt32 = !enabled ? 0xE9ECF1 : pressed ? 0x1740B0 : hovering ? 0x275BD6 : 0x3A7BFC
        paletteBackground = NSColor(md: color)
    }

    override func mouseDown(with event: NSEvent) { pressed = enabled; paint() }
    override func mouseUp(with event: NSEvent) {
        pressed = false
        paint()
        super.mouseUp(with: event)
    }

    override func layout() {
        super.layout()
        let h = ceil(title.fittingSize.height)
        title.frame = NSRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
    }
}

/// 72-pt round power button; a spinning arc while the wake is in flight.
private final class MdPowerButton: MdHotView {
    init(busy: Bool) {
        super.init(frame: NSRect(x: 0, y: 0, width: 72, height: 72))
        wantsLayer = true
        layer?.cornerRadius = 36
        paletteBackground = MdPalette.powerSurface
        layer?.borderWidth = 1.5
        paletteBorder = MdPalette.surface
        shadow = {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.12)
            shadow.shadowBlurRadius = 18
            shadow.shadowOffset = NSSize(width: 0, height: -6)
            return shadow
        }()
        let icon = NSImageView(frame: NSRect(x: 20, y: 20, width: 32, height: 32))
        icon.image = MdShellStyle.symbol("power", 26, weight: .medium)
        icon.contentTintColor = busy ? MdPalette.accentText.withAlphaComponent(0.55) : MdPalette.accentText
        addSubview(icon)
        if busy {
            let arc = CAShapeLayer()
            arc.frame = NSRect(x: 4, y: 4, width: 64, height: 64)
            arc.path = CGPath(ellipseIn: CGRect(x: 1.25, y: 1.25, width: 61.5, height: 61.5), transform: nil)
            arc.fillColor = nil
            arc.strokeColor = MdPalette.rgb(0x3A7BFC).cgColor
            arc.lineWidth = 2.5
            arc.lineCap = .round
            arc.strokeEnd = 0.3
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -2 * Double.pi
            spin.duration = 1
            spin.repeatCount = .infinity
            arc.add(spin, forKey: "spin")
            layer?.addSublayer(arc)
        }
        onHover = { [weak self] hot in
            self?.shadow?.shadowColor = NSColor.black.withAlphaComponent(hot ? 0.18 : 0.12)
            self?.paletteBackground = (hot ? MdPalette.powerHover : MdPalette.powerSurface)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// UU's small grey button (E9EBEE, hover DFE1E5, radius 4, 13 pt).
private final class MdGreyButton: MdHotView {
    private let title: NSTextField

    init(_ text: String, height: CGFloat, minWidth: CGFloat = 72) {
        title = MdShellStyle.label(text, .systemFont(ofSize: 13), MdShellStyle.text)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        title.alignment = .center
        addSubview(title)
        frame.size = NSSize(width: max(minWidth, ceil(title.fittingSize.width) + 28), height: height)
        paint()
        onHover = { [weak self] _ in self?.paint() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func paint() {
        paletteBackground = NSColor(md: hovering ? 0xDFE1E5 : 0xE9EBEE)
    }

    override func layout() {
        super.layout()
        let h = ceil(title.fittingSize.height)
        title.frame = NSRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
    }
}

/// 收藏设备: grey rows with 连接 and ···, 「添加收藏设备」 above them.
private final class MdFavoritesPage: MdScrollPage {
    private typealias Actions = (String, Any?) -> Void
    override var kind: String { "favorites" }

    override func send(_ id: String, _ value: Any? = nil) {
        shell?.sendDartFavorites(from: self, id, value)
    }

    override func build(_ state: [String: Any], width: CGFloat) -> CGFloat {
        let native = (state["nativeCoreRevision"] as? Int).flatMap { shell?.favoritesActions($0) }
        let left: CGFloat = 40, listWidth = min(1080, width - 80)
        let add = MdGreyButton(state["add"] as? String ?? "", height: 24)
        add.frame.origin = NSPoint(x: left + listWidth - add.frame.width, y: 15)
        add.onClick = native.map { send in { send("add", nil) } }
            ?? { [weak self] in self?.send("add") }
        content.addSubview(add)
        var y = add.frame.maxY + 10
        let rows = state["rows"] as? [[String: Any]] ?? []
        if rows.isEmpty, let empty = state["empty"] as? [String: Any] {
            let view = emptyView(empty, width: listWidth)
            view.frame.origin = NSPoint(x: left, y: y + 80)
            content.addSubview(view)
            return view.frame.maxY + 28
        }
        let menu = state["menu"] as? [[String: Any]] ?? []
        let connect = state["connect"] as? String ?? ""
        let cards = MdDeviceCards(x: left, y: y, width: listWidth, count: rows.count,
                                  clip: scroll.contentView) { [weak self] index in
            self?.favoriteRow(rows[index], width: listWidth, connect: connect, menu: menu, native: native)
        }
        content.addSubview(cards)
        return cards.frame.maxY + 20
    }

    private func favoriteRow(_ row: [String: Any], width: CGFloat, connect: String,
                             menu: [[String: Any]], native: Actions?) -> NSView {
        let id = row["id"] as? String ?? ""
        let card = MdCardView()
        card.frame = NSRect(x: 0, y: 0, width: width, height: 56)
        card.layer?.cornerRadius = 6
        card.paletteBorder = NSColor(md: 0xEBEDF0)
        card.restColor = NSColor(md: 0xF7F8FA)
        card.hoverColor = NSColor(md: 0xF2F3F5)
        card.onClick = native.map { send in { send("open", id) } }
            ?? { [weak self] in self?.send("open", id) }
        card.onDoubleClick = native.map { send in { send("followConnect", id) } }
            ?? { [weak self] in self?.send("connect", id) }

        let tile = MdPaletteView(frame: NSRect(x: 15, y: 12, width: 32, height: 32))
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 6
        tile.paletteBackground = row["online"] as? Bool == false ? MdShellStyle.offlineTile : MdShellStyle.accent
        let glyph = NSImageView(frame: NSRect(x: 5, y: 5, width: 22, height: 22))
        glyph.image = MdShellStyle.symbol(row["symbol"] as? String ?? "desktopcomputer", 15, weight: .semibold,
                                          fallback: "desktopcomputer")
        glyph.contentTintColor = .white
        tile.addSubview(glyph)
        card.addSubview(tile)

        let more = MdIconButton(symbol: "ellipsis", size: 14, tint: MdShellStyle.textMuted)
        more.layer?.cornerRadius = 4
        more.frame = NSRect(x: width - 14 - 24, y: 17, width: 24, height: 22)
        if let native = native {
            more.onClick = { [weak more] in
                guard let more = more,
                      let choice = MdNativeMenu.popUp(menu, below: more, alignLeft: false) else { return }
                native("menu", ["peer": id, "choice": choice])
            }
        } else {
            more.onClick = { [weak self, weak more] in
                guard let self = self, let more = more,
                      let choice = MdNativeMenu.popUp(menu, below: more, alignLeft: false) else { return }
                self.send("menu", ["peer": id, "choice": choice])
            }
        }
        card.addSubview(more)
        let button = MdGreyButton(connect, height: 22)
        button.frame.origin = NSPoint(x: more.frame.minX - 6 - button.frame.width, y: 17)
        button.onClick = native.map { send in { send("connect", id) } }
            ?? { [weak self] in self?.send("connect", id) }
        card.addSubview(button)

        let name = MdShellStyle.label(row["name"] as? String ?? "", .systemFont(ofSize: 14), MdShellStyle.text)
        name.frame = NSRect(x: 57, y: 18, width: max(0, button.frame.minX - 12 - 57), height: 20)
        card.addSubview(name)
        return card
    }

    private func emptyView(_ empty: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        let icon = NSImageView(frame: NSRect(x: (width - 40) / 2, y: 0, width: 40, height: 40))
        icon.image = MdShellStyle.symbol("bookmark", 28)
        icon.contentTintColor = MdShellStyle.textMuted
        let title = MdShellStyle.label(empty["title"] as? String ?? "", .systemFont(ofSize: 14, weight: .medium),
                                       MdShellStyle.text)
        title.alignment = .center
        title.frame = NSRect(x: 0, y: 52, width: width, height: 19)
        let hint = MdShellStyle.label(empty["hint"] as? String ?? "", .systemFont(ofSize: 12.5), MdShellStyle.textMuted)
        hint.alignment = .center
        hint.frame = NSRect(x: 0, y: 77, width: width, height: 17)
        [icon, title, hint].forEach(view.addSubview)
        return view
    }
}

/// 开始协助: setup cards, 本设备 (ID, verification code) and 远控伙伴设备.
private final class MdAssistPage: MdScrollPage, NSTextFieldDelegate {
    override var kind: String { "assist" }
    private var showCode = true
    /// Kept across rebuilds so typing and focus survive state updates.
    private let partnerField = MdCenteredTextField()
    private var connectButton: MdFilledButton?
    private var rebuildAfterEditing = false
    private var renderedRevision: Int?
    fileprivate var isBootstrap: Bool { state?["bootstrapAssist"] as? Bool == true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        partnerField.font = .systemFont(ofSize: 13)
        partnerField.bezelStyle = .roundedBezel
        partnerField.focusRingType = .default
        partnerField.delegate = self
        partnerField.target = self
        partnerField.action = #selector(submit)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func rebuild() {
        let editor = partnerField.currentEditor()
        if (editor as? NSTextView)?.hasMarkedText() == true {
            rebuildAfterEditing = true
            return
        }
        rebuildAfterEditing = false
        let selection = editor?.selectedRange
        super.rebuild()
        if editor != nil, window?.makeFirstResponder(partnerField) == true, let range = selection {
            partnerField.currentEditor()?.selectedRange = range
        }
    }

    private var partnerId: String { partnerField.stringValue.replacingOccurrences(of: " ", with: "") }

    func clearCode() {
        if var state = state, var device = state["device"] as? [String: Any],
           let code = device["code"] as? String, !code.isEmpty {
            device["code"] = ""
            state["device"] = device
            update(state)
        }
        if rebuildAfterEditing {
            rebuildAfterEditing = false
            super.rebuild()
        }
    }

    @objc private func submit() {
        guard !partnerId.isEmpty else { return }
        sendAction("connect", partnerId, revision: renderedRevision)
    }

    func performDeviceGridConnect(_ id: String) {
        guard state?["partner"] is [String: Any] else { return }
        sendAction("connect", id, revision: renderedRevision)
    }

    private func sendAction(_ id: String, _ value: Any? = nil, revision: Int?,
                            apply: (@MainActor @Sendable () -> Void)? = nil) {
        guard revision == renderedRevision else { return }
        shell?.sendAssistPage(from: self, revision: revision, id, value, apply: apply)
    }

    func controlTextDidChange(_ obj: Notification) { updateConnect() }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard rebuildAfterEditing else { return }
        DispatchQueue.main.async { [weak self] in
            if let self = self, self.rebuildAfterEditing { self.rebuild() }
        }
    }

    private func updateConnect() {
        let on = !partnerField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
        connectButton?.setEnabled(on) { [weak self] in self?.submit() }
    }

    override func build(_ state: [String: Any], width: CGFloat) -> CGFloat {
        renderedRevision = state["nativeCoreAssistRevision"] as? Int
        let cardWidth = min(680, width - 80)
        let left = floor((width - cardWidth) / 2)
        var y: CGFloat = 28
        let setup = state["setup"] as? [[String: Any]] ?? []
        for (index, item) in setup.enumerated() {
            let card = setupCard(item, width: cardWidth, index: index)
            card.frame.origin = NSPoint(x: left, y: y)
            content.addSubview(card)
            y = card.frame.maxY + (index == setup.count - 1 ? 18 : 10)
        }
        if state["partnerOnly"] as? Bool != true {
            let device = deviceCard(state["device"] as? [String: Any] ?? [:], width: cardWidth)
            device.frame.origin = NSPoint(x: left, y: y)
            content.addSubview(device)
            y = device.frame.maxY + 18
        }
        guard let partnerState = state["partner"] as? [String: Any] else { return y + 10 }
        let partner = partnerCard(partnerState, width: cardWidth)
        partner.frame.origin = NSPoint(x: left, y: y)
        content.addSubview(partner)
        return partner.frame.maxY + 28
    }

    /// mdCard(): FAFAFA, 1 pt EBEBEB, radius 8.
    private static func card(width: CGFloat, height: CGFloat) -> MdFlippedView {
        let card = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        card.wantsLayer = true
        card.paletteBackground = NSColor(md: 0xFAFAFA)
        card.layer?.cornerRadius = 8
        card.layer?.borderWidth = 1
        card.paletteBorder = NSColor(md: 0xEBEBEB)
        return card
    }

    private static func line(_ card: NSView, y: CGFloat, width: CGFloat) {
        let line = MdPaletteView(frame: NSRect(x: 20, y: y, width: width - 40, height: 1))
        line.wantsLayer = true
        line.paletteBackground = NSColor(md: 0xEBEBEB)
        card.addSubview(line)
    }

    private static let h2 = NSFont.systemFont(ofSize: 16, weight: .semibold)
    private static let caption = NSFont.systemFont(ofSize: 12)

    private static func big(_ text: String, size: CGFloat = 24, mono: Bool = false) -> NSTextField {
        let field = NSTextField(labelWithAttributedString: NSAttributedString(string: text, attributes: [
            .font: mono ? NSFont.monospacedSystemFont(ofSize: size, weight: .bold)
                        : NSFont.systemFont(ofSize: size, weight: .bold),
            .foregroundColor: MdShellStyle.text,
            .kern: 0.5,
        ]))
        field.lineBreakMode = .byClipping
        return field
    }

    private func setupCard(_ item: [String: Any], width: CGFloat, index: Int) -> NSView {
        let card = Self.card(width: width, height: 57)
        let tile = MdPaletteView(frame: NSRect(x: 14, y: 14.5, width: 28, height: 28))
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 6
        tile.paletteBackground = NSColor(md: 0xFEF3C7)
        let icon = NSImageView(frame: NSRect(x: 5, y: 5, width: 18, height: 18))
        icon.image = MdShellStyle.symbol(item["symbol"] as? String ?? "exclamationmark.triangle.fill", 13,
                                         fallback: "exclamationmark.triangle.fill")
        icon.contentTintColor = NSColor(md: 0xD97706)
        tile.addSubview(icon)
        card.addSubview(tile)
        let button = MdFilledButton(item["action"] as? String ?? "", minWidth: 0, padding: 12,
                                    font: .systemFont(ofSize: 12, weight: .medium), radius: 6)
        button.frame.origin = NSPoint(x: width - 14 - button.frame.width, y: 13.5)
        let revision = renderedRevision
        button.onClick = { [weak self] in self?.sendAction("setup", index, revision: revision) }
        card.addSubview(button)
        let textWidth = button.frame.minX - 12 - 54
        let title = MdShellStyle.label(item["title"] as? String ?? "", .systemFont(ofSize: 14, weight: .medium),
                                       MdShellStyle.text)
        title.frame = NSRect(x: 54, y: 10, width: textWidth, height: 19)
        let body = MdShellStyle.label(item["body"] as? String ?? "", Self.caption, MdShellStyle.textSecondary)
        body.frame = NSRect(x: 54, y: 31, width: textWidth, height: 16)
        card.addSubview(title)
        card.addSubview(body)
        return card
    }

    private func deviceCard(_ device: [String: Any], width: CGFloat) -> NSView {
        let revision = renderedRevision
        let card = Self.card(width: width, height: 162)
        let title = MdShellStyle.label(device["title"] as? String ?? "", Self.h2, MdShellStyle.text)
        title.frame = NSRect(x: 20, y: 17, width: 200, height: 22)
        card.addSubview(title)
        // Header: 允许他人远程协助 + switch, right-aligned.
        let service = device["service"] as? Bool == true
        let toggle: NSControl
        if #available(macOS 10.15, *) {
            let control = NSSwitch()
            control.controlSize = .small
            control.state = service ? .on : .off
            control.sizeToFit()
            toggle = control
        } else {
            let control = NSButton(checkboxWithTitle: "", target: nil, action: nil)
            control.state = service ? .on : .off
            control.sizeToFit()
            toggle = control
        }
        toggle.target = self
        toggle.tag = revision ?? 0
        toggle.action = #selector(serviceToggled(_:))
        toggle.frame.origin = NSPoint(x: width - 20 - toggle.frame.width, y: 28 - toggle.frame.height / 2)
        card.addSubview(toggle)
        let allow = MdShellStyle.label(device["allow"] as? String ?? "", Self.caption, MdShellStyle.textSecondary)
        let allowWidth = ceil(allow.fittingSize.width) + 1
        allow.frame = NSRect(x: toggle.frame.minX - 8 - allowWidth, y: 20, width: allowWidth, height: 16)
        card.addSubview(allow)
        Self.line(card, y: 52, width: width)

        let inner = width - 40
        let leftWidth = floor(inner * 0.4)
        let idLabel = MdShellStyle.label(device["idLabel"] as? String ?? "", Self.caption, MdShellStyle.textSecondary)
        idLabel.frame = NSRect(x: 20, y: 68, width: leftWidth - 8, height: 16)
        card.addSubview(idLabel)
        let id = Self.big(device["id"] as? String ?? "")
        id.isSelectable = true
        id.frame = NSRect(x: 20, y: 94, width: leftWidth - 8, height: 30)
        card.addSubview(id)

        let x0 = 20 + leftWidth
        let methodLabel = MdShellStyle.label(device["methodLabel"] as? String ?? "", Self.caption,
                                             MdShellStyle.textSecondary)
        let methodWidth = ceil(methodLabel.fittingSize.width) + 1
        methodLabel.frame = NSRect(x: x0, y: 68, width: methodWidth, height: 16)
        card.addSubview(methodLabel)
        let chip = MdChip(device["method"] as? String ?? "")
        chip.frame.origin = NSPoint(x: methodLabel.frame.maxX, y: 64)
        let methods = device["methods"] as? [[String: Any]] ?? []
        chip.onClick = { [weak self, weak chip] in
            guard let chip = chip, let choice = MdNativeMenu.popUp(methods, below: chip, alignLeft: true) else { return }
            self?.sendAction("method", choice, revision: revision)
        }
        card.addSubview(chip)

        var x = x0
        let rowY: CGFloat = 94
        if device["temp"] as? Bool == true {
            let rawCode = device["code"] as? String ?? ""
            // Fixed, equal-width cells in the 146pt slot: each dot sits exactly
            // where its character shows, one per character, and the buttons
            // after the slot never move.
            let slot = max(0, min(146, width - 20 - x0 - 150))
            let chars = rawCode.map(String.init)
            let n = max(chars.isEmpty ? 6 : chars.count, 1)
            let cell = min(20, slot / CGFloat(n))
            let size = min(24, cell * 1.15)
            let dot = (size * 0.34).rounded()
            for i in 0..<n {
                let cx = x + cell * CGFloat(i)
                if showCode, i < chars.count {
                    // Monospaced: a wide letter (m, w) no longer spills out of
                    // its cell and crowds the next one; gaps stay even.
                    let ch = Self.big(chars[i], size: size, mono: true)
                    ch.alignment = .center
                    let h = ceil(ch.fittingSize.height)
                    ch.frame = NSRect(x: cx - 4, y: rowY + (30 - h) / 2, width: cell + 8, height: h)
                    card.addSubview(ch)
                } else {
                    let d = NSView(frame: NSRect(x: cx + (cell - dot) / 2, y: rowY + (30 - dot) / 2, width: dot, height: dot))
                    d.wantsLayer = true
                    d.layer?.cornerRadius = dot / 2
                    d.layer?.backgroundColor = MdShellStyle.text.cgColor
                    card.addSubview(d)
                }
            }
            x += slot + 8
            let eye = MdIconButton(symbol: showCode ? "eye" : "eye.slash", size: 14, tint: MdShellStyle.textSecondary,
                                   tooltip: device[showCode ? "hide" : "show"] as? String)
            eye.layer?.cornerRadius = 13.5
            eye.frame = NSRect(x: x, y: rowY + 1.5, width: 27, height: 27)
            eye.onClick = { [weak self] in
                self?.sendAction("toggleCode", revision: revision) { [weak self] in
                    guard let self = self else { return }
                    self.showCode.toggle()
                    self.rebuild()
                }
            }
            card.addSubview(eye)
            let gear = MdIconButton(symbol: "gearshape", size: 14, tint: MdShellStyle.textSecondary,
                                    tooltip: device["codeSettings"] as? String)
            gear.layer?.cornerRadius = 13.5
            gear.frame = NSRect(x: eye.frame.maxX, y: rowY + 1.5, width: 27, height: 27)
            let codeMenu = device["codeMenu"] as? [[String: Any]] ?? []
            gear.onClick = { [weak self, weak gear] in
                guard let gear = gear, let choice = MdNativeMenu.popUp(codeMenu, below: gear, alignLeft: false) else { return }
                self?.sendAction("codeMenu", choice, revision: revision)
            }
            card.addSubview(gear)
            x = gear.frame.maxX + 6
            let share = MdSmallButton(device["share"] as? String ?? "")
            share.frame.origin = NSPoint(x: x, y: rowY + 2)
            share.onClick = { [weak self] in self?.sendAction("share", revision: revision) }
            card.addSubview(share)
        } else {
            let code = Self.big("••••••")
            code.frame = NSRect(x: x, y: rowY, width: ceil(code.fittingSize.width) + 2, height: 30)
            card.addSubview(code)
            x = code.frame.maxX + 10
            let change = MdSmallButton(device["change"] as? String ?? "")
            change.frame.origin = NSPoint(x: x, y: rowY + 2)
            change.onClick = { [weak self] in self?.sendAction("change", revision: revision) }
            card.addSubview(change)
            let copy = MdSmallButton(device["copyId"] as? String ?? "")
            copy.frame.origin = NSPoint(x: change.frame.maxX + 6, y: rowY + 2)
            copy.onClick = { [weak self] in self?.sendAction("copyId", revision: revision) }
            card.addSubview(copy)
        }
        let caption = MdShellStyle.label(device["caption"] as? String ?? "", Self.caption, MdShellStyle.textSecondary)
        caption.frame = NSRect(x: x0, y: rowY + 34, width: width - 20 - x0, height: 16)
        card.addSubview(caption)
        return card
    }

    @objc private func serviceToggled(_ sender: NSControl) {
        let revision = sender.tag == 0 ? nil : sender.tag
        let on: Bool
        if #available(macOS 10.15, *), let toggle = sender as? NSSwitch {
            on = toggle.state == .on
            if revision != nil { toggle.state = on ? .off : .on }
        } else if let toggle = sender as? NSButton {
            on = toggle.state == .on
            if revision != nil { toggle.state = on ? .off : .on }
        } else {
            return
        }
        sendAction("service", on, revision: revision)
    }

    private func partnerCard(_ partner: [String: Any], width: CGFloat) -> NSView {
        let card = Self.card(width: width, height: 160)
        let title = MdShellStyle.label(partner["title"] as? String ?? "", Self.h2, MdShellStyle.text)
        title.frame = NSRect(x: 20, y: 17, width: width - 40, height: 22)
        let subtitle = MdShellStyle.label(partner["subtitle"] as? String ?? "", Self.caption, MdShellStyle.textSecondary)
        subtitle.frame = NSRect(x: 20, y: 42, width: width - 40, height: 16)
        Self.line(card, y: 70, width: width)
        let label = MdShellStyle.label(partner["label"] as? String ?? "", Self.caption, MdShellStyle.textSecondary)
        label.frame = NSRect(x: 20, y: 82, width: width - 40, height: 16)
        partnerField.placeholderString = partner["placeholder"] as? String
        partnerField.setAccessibilityLabel(label.stringValue)
        partnerField.frame = NSRect(x: 20, y: 106, width: 220, height: 30)
        let button = MdFilledButton(partner["connect"] as? String ?? "", height: 30, minWidth: 96, radius: 6)
        button.frame.origin = NSPoint(x: partnerField.frame.maxX + 12, y: 106)
        connectButton = button
        [title, subtitle, label, partnerField, button].forEach(card.addSubview)
        updateConnect()
        return card
    }
}

/// 验证方式 chip: 12-pt label + chevron, hover tint.
private final class MdChip: MdHotView {
    init(_ text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        let label = MdShellStyle.label(text, .systemFont(ofSize: 12, weight: .medium), MdShellStyle.text)
        let width = ceil(label.fittingSize.width) + 1
        label.frame = NSRect(x: 6, y: 4, width: width, height: 16)
        let chevron = NSImageView(frame: NSRect(x: label.frame.maxX + 1, y: 4, width: 16, height: 16))
        chevron.image = MdShellStyle.symbol("chevron.down", 9, weight: .semibold)
        chevron.contentTintColor = MdShellStyle.textSecondary
        addSubview(label)
        addSubview(chevron)
        frame.size = NSSize(width: chevron.frame.maxX + 4, height: 24)
        onHover = { [weak self] hot in
            self?.paletteBackground = hot ? MdPalette.hoverOverlay : nil
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// Assist page's pill button (E9ECF1, radius 5, 12-pt medium).
private final class MdSmallButton: MdHotView {
    init(_ text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        let label = MdShellStyle.label(text, .systemFont(ofSize: 12, weight: .medium), MdShellStyle.text)
        let size = label.fittingSize
        label.frame = NSRect(x: 10, y: 5, width: ceil(size.width) + 1, height: 16)
        addSubview(label)
        frame.size = NSSize(width: label.frame.maxX + 10, height: 26)
        let paint: (Bool) -> Void = { [weak self] hot in
            self?.paletteBackground = NSColor(md: hot ? 0xDFE2E8 : 0xE9ECF1)
        }
        paint(false)
        onHover = paint
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// 我的: profile header, then grouped sections (账号安全, 我的设备).
private final class MdAccountPage: MdScrollPage {
    override var kind: String { "account" }

    override func build(_ state: [String: Any], width: CGFloat) -> CGFloat {
        let cardWidth = min(680, width - 72)
        let left = floor((width - cardWidth) / 2)
        let header = headerCard(state, width: cardWidth)
        header.frame.origin = NSPoint(x: left, y: 24)
        content.addSubview(header)
        var y = header.frame.maxY + 22
        for section in state["sections"] as? [[String: Any]] ?? [] {
            let view = sectionView(section, width: cardWidth)
            view.frame.origin = NSPoint(x: left, y: y)
            content.addSubview(view)
            y = view.frame.maxY + 22
        }
        return y + 6
    }

    private static func card(width: CGFloat, height: CGFloat) -> MdFlippedView {
        let card = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        card.wantsLayer = true
        card.paletteBackground = NSColor(md: 0xFAFAFA)
        card.layer?.cornerRadius = 8
        card.layer?.borderWidth = 1
        card.paletteBorder = NSColor(md: 0xEBEBEB)
        card.layer?.masksToBounds = true
        return card
    }

    private func headerCard(_ state: [String: Any], width: CGFloat) -> NSView {
        let card = Self.card(width: width, height: 88)
        let avatar = MdAvatarView(image: shell?.image(state["avatar"] as? String),
                                  initial: state["initial"] as? String ?? "?",
                                  busy: state["busy"] as? Bool == true,
                                  change: state["avatarChange"] as? String ?? "")
        avatar.frame = NSRect(x: 18, y: 16, width: 56, height: 56)
        avatar.toolTip = state["avatarTip"] as? String
        let menu = state["avatarMenu"] as? [[String: Any]]
        if state["busy"] as? Bool != true {
            avatar.onClick = { [weak self, weak avatar] in
                guard let self = self else { return }
                guard let menu = menu else { return self.send("avatar", 0) }
                guard let avatar = avatar,
                      let choice = MdNativeMenu.popUp(menu, below: avatar, alignLeft: true) else { return }
                self.send("avatar", choice)
            }
        }
        card.addSubview(avatar)

        let signOut = MdSignOutButton(state["signOut"] as? String ?? "")
        signOut.frame.origin = NSPoint(x: width - 16 - signOut.frame.width, y: 29)
        signOut.onClick = { [weak self] in self?.send("signOut") }
        card.addSubview(signOut)

        let textLeft: CGFloat = 88, textWidth = signOut.frame.minX - 12 - 88
        let name = MdNameLine(state["name"] as? String ?? "", maxWidth: textWidth)
        name.frame.origin = NSPoint(x: textLeft, y: 22)
        name.toolTip = state["nameTip"] as? String
        name.onClick = { [weak self] in self?.send("nickname") }
        card.addSubview(name)
        let handle = MdShellStyle.label(state["handle"] as? String ?? "", .systemFont(ofSize: 12),
                                        MdShellStyle.textSecondary)
        handle.isSelectable = true
        let handleWidth = min(ceil(handle.fittingSize.width) + 2, textWidth)
        handle.frame = NSRect(x: textLeft, y: 47, width: handleWidth, height: 16)
        card.addSubview(handle)
        if let retry = state["retry"] as? String {
            let link = MdHotView()
            let label = MdShellStyle.label(retry, .systemFont(ofSize: 12), MdPalette.accentText)
            label.frame = NSRect(x: 0, y: 0, width: ceil(label.fittingSize.width) + 1, height: 16)
            link.addSubview(label)
            link.frame = NSRect(x: handle.frame.maxX, y: 47, width: label.frame.width, height: 16)
            link.onClick = { [weak self] in self?.send("retry") }
            card.addSubview(link)
        }
        return card
    }

    private func sectionView(_ section: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView()
        let title = MdShellStyle.label(section["title"] as? String ?? "", .systemFont(ofSize: 13, weight: .semibold),
                                       MdShellStyle.textSecondary)
        title.frame = NSRect(x: 4, y: 0, width: width - 8, height: 18)
        view.addSubview(title)
        if let trailing = section["trailing"] as? String {
            let label = MdShellStyle.label(trailing, .systemFont(ofSize: 12), MdShellStyle.textMuted)
            label.alignment = .right
            label.frame = NSRect(x: width - 4 - 160, y: 1, width: 160, height: 16)
            view.addSubview(label)
        }
        let rows = section["rows"] as? [[String: Any]] ?? []
        var y: CGFloat = 0
        let card = Self.card(width: width, height: 0)
        if rows.isEmpty, let empty = section["empty"] as? String {
            let label = MdShellStyle.label(empty, .systemFont(ofSize: 12), MdShellStyle.textSecondary)
            label.frame = NSRect(x: 16, y: 16, width: width - 32, height: 16)
            card.addSubview(label)
            y = 48
        }
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let line = MdPaletteView(frame: NSRect(x: 56, y: y, width: width - 56, height: 1))
                line.wantsLayer = true
                line.paletteBackground = NSColor(md: 0xF0F0F0)
                card.addSubview(line)
                y += 1
            }
            let rowView = row["id"] != nil ? linkRow(row, width: width) : deviceRow(row, width: width)
            rowView.frame.origin = NSPoint(x: 0, y: y)
            card.addSubview(rowView)
            y += rowView.frame.height
        }
        card.frame = NSRect(x: 0, y: 26, width: width, height: y)
        view.addSubview(card)
        view.frame.size = NSSize(width: width, height: card.frame.maxY)
        return view
    }

    private static func glyph(_ symbol: String, dim: Bool) -> NSView {
        let tile = MdPaletteView(frame: NSRect(x: 14, y: 13, width: 28, height: 28))
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 7
        tile.paletteBackground = (dim ? NSColor(md: 0xF0F1F3) : MdShellStyle.accentSoft)
        let icon = NSImageView(frame: NSRect(x: 4, y: 4, width: 20, height: 20))
        icon.image = MdShellStyle.symbol(symbol, 13, weight: .medium, fallback: "desktopcomputer")
        icon.contentTintColor = dim ? MdShellStyle.offlineTile : MdPalette.accentText
        tile.addSubview(icon)
        return tile
    }

    private func linkRow(_ row: [String: Any], width: CGFloat) -> NSView {
        let view = MdHotView(frame: NSRect(x: 0, y: 0, width: width, height: 54))
        view.wantsLayer = true
        view.addSubview(Self.glyph(row["symbol"] as? String ?? "lock", dim: false))
        let arrow = NSImageView(frame: NSRect(x: width - 14 - 14, y: 20, width: 14, height: 14))
        arrow.image = MdShellStyle.symbol("arrow.up.right", 10, weight: .semibold)
        let value = MdShellStyle.label(row["value"] as? String ?? "", .systemFont(ofSize: 12.5), MdShellStyle.textMuted)
        let valueWidth = ceil(value.fittingSize.width) + 1
        value.frame = NSRect(x: arrow.frame.minX - 4 - valueWidth, y: 18, width: valueWidth, height: 17)
        let label = MdShellStyle.label(row["label"] as? String ?? "", .systemFont(ofSize: 14, weight: .medium),
                                       MdShellStyle.text)
        label.frame = NSRect(x: 56, y: 17, width: value.frame.minX - 12 - 56, height: 19)
        [arrow, value, label].forEach(view.addSubview)
        let paint: (Bool) -> Void = { [weak view] hot in
            view?.paletteBackground = hot ? NSColor(md: 0xF5F5F5) : nil
            value.textColor = hot ? MdPalette.accentText : MdShellStyle.textMuted
            arrow.contentTintColor = hot ? MdPalette.accentText : MdShellStyle.textMuted
        }
        paint(false)
        view.onHover = paint
        let id = row["id"] as? String ?? ""
        view.onClick = { [weak self] in self?.send("row", id) }
        return view
    }

    private func deviceRow(_ row: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 56))
        let online = row["online"] as? Bool == true
        view.addSubview(Self.glyph(row["symbol"] as? String ?? "desktopcomputer", dim: !online))
        // Status chip: 22 high, green when online.
        let status = MdShellStyle.label(row["status"] as? String ?? "", .systemFont(ofSize: 11.5, weight: .medium),
                                        online ? NSColor(md: 0x248A3D) : MdShellStyle.textMuted)
        let statusWidth = ceil(status.fittingSize.width) + 1
        let chip = MdPaletteView(frame: NSRect(x: 0, y: 17, width: 8 + 6 + 5 + statusWidth + 8, height: 22))
        chip.frame.origin.x = width - 14 - chip.frame.width
        chip.wantsLayer = true
        chip.layer?.cornerRadius = 11
        chip.paletteBackground = NSColor(md: online ? 0xE8F8EC : 0xF0F1F3)
        let dot = MdPaletteView(frame: NSRect(x: 8, y: 8, width: 6, height: 6))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.paletteBackground = (online ? MdShellStyle.online : NSColor(md: 0xD0D2D6))
        status.frame = NSRect(x: 19, y: 3, width: statusWidth, height: 16)
        chip.addSubview(dot)
        chip.addSubview(status)
        view.addSubview(chip)

        let textRight = chip.frame.minX - 12
        let name = MdShellStyle.label(row["label"] as? String ?? "", .systemFont(ofSize: 14, weight: .medium),
                                      MdShellStyle.text)
        var tag: NSView?
        var tagWidth: CGFloat = 0
        if let text = row["tag"] as? String {
            let label = MdShellStyle.label(text, .systemFont(ofSize: 10.5), MdPalette.accentText)
            let size = label.fittingSize
            let box = MdPaletteView(frame: NSRect(x: 0, y: 11, width: ceil(size.width) + 10, height: 16))
            box.wantsLayer = true
            box.layer?.cornerRadius = 4
            box.paletteBackground = MdShellStyle.accentSoft
            label.frame = NSRect(x: 5, y: (16 - ceil(size.height)) / 2, width: ceil(size.width) + 1, height: ceil(size.height))
            box.addSubview(label)
            tag = box
            tagWidth = box.frame.width + 6
        }
        name.frame = NSRect(x: 56, y: 9, width: max(0, min(ceil(name.fittingSize.width) + 1, textRight - 56 - tagWidth)),
                            height: 19)
        view.addSubview(name)
        if let tag = tag {
            tag.frame.origin.x = name.frame.maxX + 6
            view.addSubview(tag)
        }
        let detail = MdShellStyle.label(row["detail"] as? String ?? "", .monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                                        MdShellStyle.textMuted)
        detail.frame = NSRect(x: 56, y: 30, width: textRight - 56, height: 16)
        view.addSubview(detail)
        return view
    }
}

/// Round account avatar: the picture, else the initial on the brand
/// gradient; a dark overlay with a camera on hover (spinner while busy).
private final class MdAvatarView: MdHotView {
    private let overlay = NSView()

    init(image: NSImage?, initial: String, busy: Bool, change: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 56, height: 56))
        wantsLayer = true
        layer?.cornerRadius = 28
        layer?.masksToBounds = true
        if let image = image {
            let face = CALayer()
            face.frame = bounds
            face.contents = image
            face.contentsGravity = .resizeAspectFill
            layer?.addSublayer(face)
            layer?.borderWidth = 0.5
            paletteBorder = MdPalette.hoverOverlay
        } else {
            let gradient = CAGradientLayer()
            gradient.frame = bounds
            gradient.colors = [MdPalette.rgb(0x5397FF).cgColor, MdPalette.rgb(0x2678F6).cgColor]
            gradient.startPoint = CGPoint(x: 0, y: 1)
            gradient.endPoint = CGPoint(x: 1, y: 0)
            layer?.addSublayer(gradient)
            let letter = MdShellStyle.label(initial, .systemFont(ofSize: 56 * 0.42, weight: .semibold), .white)
            letter.alignment = .center
            let height = ceil(letter.fittingSize.height)
            letter.frame = NSRect(x: 0, y: (56 - height) / 2, width: 56, height: height)
            addSubview(letter)
        }
        overlay.frame = bounds
        overlay.wantsLayer = true
        overlay.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.42).cgColor
        if busy {
            let spinner = NSProgressIndicator(frame: NSRect(x: 19, y: 19, width: 18, height: 18))
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.appearance = NSAppearance(named: .darkAqua)
            spinner.startAnimation(nil)
            overlay.addSubview(spinner)
        } else {
            let camera = NSImageView(frame: NSRect(x: 19, y: 11, width: 18, height: 18))
            camera.image = MdShellStyle.symbol("camera", 13)
            camera.contentTintColor = .white
            let label = MdShellStyle.label(change, .systemFont(ofSize: 10.5, weight: .medium), .white)
            label.alignment = .center
            label.frame = NSRect(x: 0, y: 30, width: 56, height: 14)
            overlay.addSubview(camera)
            overlay.addSubview(label)
        }
        overlay.alphaValue = busy ? 1 : 0
        addSubview(overlay)
        onHover = { [weak self] hot in
            guard let self = self, !busy else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                self.overlay.animator().alphaValue = hot ? 1 : 0
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// Nickname with a pencil that brightens on hover.
private final class MdNameLine: MdHotView {
    init(_ name: String, maxWidth: CGFloat) {
        super.init(frame: .zero)
        let label = MdShellStyle.label(name, .systemFont(ofSize: 16, weight: .semibold), MdShellStyle.text)
        let width = min(ceil(label.fittingSize.width) + 1, max(0, maxWidth - 20))
        label.frame = NSRect(x: 0, y: 0, width: width, height: 21)
        let pencil = NSImageView(frame: NSRect(x: width + 6, y: 3.5, width: 14, height: 14))
        pencil.image = MdShellStyle.symbol("pencil", 11, weight: .medium)
        addSubview(label)
        addSubview(pencil)
        frame.size = NSSize(width: pencil.frame.maxX, height: 21)
        let paint: (Bool) -> Void = { hot in
            pencil.contentTintColor = hot ? MdPalette.accentText : MdShellStyle.textMuted
            pencil.alphaValue = hot ? 1 : 0.45
        }
        paint(false)
        onHover = paint
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// 退出登录: white pill that turns red on hover.
private final class MdSignOutButton: MdHotView {
    init(_ text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 15
        layer?.borderWidth = 1
        let label = MdShellStyle.label(text, .systemFont(ofSize: 12.5, weight: .medium), MdShellStyle.textSecondary)
        let size = label.fittingSize
        label.frame = NSRect(x: 14, y: (30 - ceil(size.height)) / 2, width: ceil(size.width) + 1, height: ceil(size.height))
        addSubview(label)
        frame.size = NSSize(width: label.frame.maxX + 14, height: 30)
        let paint: (Bool) -> Void = { [weak self] hot in
            self?.paletteBackground = (hot ? NSColor(md: 0xFFF1F1) : MdPalette.surface)
            self?.paletteBorder = NSColor(md: hot ? 0xF6C9CA : 0xEBEBEB)
            label.textColor = hot ? NSColor(md: 0xE63E2A) : MdShellStyle.textSecondary
        }
        paint(false)
        onHover = paint
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

// MARK: - Native forms (settings window, sheets)

/// Renders Flutter's form schema (groups of rows) with native controls and
/// reports clicks through [send] as (id, value). Text fields keep their text
/// across renders; it is replaced only when a field's "rev" moves. Buttons
/// carry what is typed in the fields as {fields: {id: text}}.
final class MdForm: NSObject, NSTextFieldDelegate {
    var send: (String, Any?) -> Void = { _, _ in }
    private var fields: [String: (field: NSTextField, rev: String)] = [:]
    /// Per field: its row's "maxLength" (0: none) and whether every edit is
    /// sent as "_field" {id, fields} ("live").
    private var limits: [ObjectIdentifier: (id: String, max: Int, live: Bool)] = [:]
    private var deferredRender: (() -> Void)?

    func deferRender(in window: NSWindow?, _ render: @escaping () -> Void) -> Bool {
        guard (window?.firstResponder as? NSTextView)?.hasMarkedText() == true else {
            deferredRender = nil
            return false
        }
        deferredRender = render
        return true
    }

    private func flushRender() {
        guard deferredRender != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let render = self.deferredRender else { return }
            self.deferredRender = nil
            render()
        }
    }
    private var actions: [ObjectIdentifier: (id: String, kind: String)] = [:]
    private var hairline: CGFloat = 0.5
    /// Width of the field labels in the group being laid out (the widest).
    private var fieldLabelWidth: CGFloat = 92

    func fieldValues() -> [String: String] {
        fields.mapValues { $0.field.stringValue }
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField,
              let limit = limits[ObjectIdentifier(field)],
              (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        flushRender()
        if limit.max > 0, field.stringValue.count > limit.max {
            field.stringValue = String(field.stringValue.prefix(limit.max))
            NSSound.beep()
        }
        if limit.live { send("_field", ["id": limit.id, "fields": fieldValues()]) }
    }

    func controlTextDidEndEditing(_ obj: Notification) { flushRender() }

    /// Starts a render: forgets the old controls and returns a closure that
    /// puts the keyboard focus (and selection) back into the same field.
    func begin(in window: NSWindow?) -> () -> Void {
        hairline = 1 / (window?.backingScaleFactor ?? 2)
        let responder = window?.firstResponder as? NSTextView
        let focused = fields.values.first { $0.field.currentEditor() != nil && $0.field.currentEditor() === responder }?.field
        let selection = responder?.selectedRange()
        actions = [:]
        limits = [:]
        return { [weak window] in
            guard let field = focused, field.window != nil, window?.makeFirstResponder(field) == true,
                  let range = selection else { return }
            if let editor = field.currentEditor(), NSMaxRange(range) <= (editor.string as NSString).length {
                editor.selectedRange = range
            }
        }
    }

    /// Lays [groups] out in [view] from ([x], [y]); returns the bottom of the
    /// last group plus a 10-pt gap. A lock banner goes above the first locked
    /// group when [lock] is set.
    func render(_ groups: [[String: Any]], lock: [String: Any]?, in view: NSView,
                x: CGFloat, y top: CGFloat, width: CGFloat) -> CGFloat {
        var y = top
        var bannerShown = false
        for group in groups {
            let locked = group["locked"] as? Bool == true && lock != nil
            if locked, !bannerShown, let lock = lock {
                let banner = lockBanner(lock, width: width)
                banner.frame.origin = NSPoint(x: x, y: y)
                view.addSubview(banner)
                y = banner.frame.maxY + 14
                bannerShown = true
            }
            let groupView = self.groupView(group, width: width, locked: locked)
            groupView.frame.origin = NSPoint(x: x, y: y)
            view.addSubview(groupView)
            y = groupView.frame.maxY + 10
        }
        return y
    }

    @objc private func controlChanged(_ sender: NSControl) {
        guard let action = actions[ObjectIdentifier(sender)] else { return }
        switch action.kind {
        case "toggle":
            var on = (sender as? NSButton)?.state == .on
            if #available(macOS 10.15, *), let toggle = sender as? NSSwitch { on = toggle.state == .on }
            send(action.id, on)
        case "select":
            send(action.id, (sender as? NSPopUpButton)?.indexOfSelectedItem ?? -1)
        default:
            send(action.id, ["fields": fieldValues()])
        }
    }

    private func lockBanner(_ lock: [String: Any], width: CGFloat) -> NSView {
        let banner = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 46))
        banner.wantsLayer = true
        banner.layer?.cornerRadius = 10
        banner.paletteBackground = MdShellStyle.accent.withAlphaComponent(0.08)
        banner.layer?.borderWidth = 1
        banner.paletteBorder = MdShellStyle.accent.withAlphaComponent(0.18)
        let icon = NSImageView(frame: NSRect(x: 14, y: 14, width: 18, height: 18))
        icon.image = MdShellStyle.symbol("lock", 13)
        icon.contentTintColor = MdPalette.accentText
        let button = NSButton(title: lock["button"] as? String ?? "", target: self, action: #selector(controlChanged(_:)))
        button.bezelStyle = .rounded
        button.bezelColor = MdShellStyle.accent
        button.sizeToFit()
        button.frame.origin = NSPoint(x: width - 10 - button.frame.width, y: (46 - button.frame.height) / 2)
        actions[ObjectIdentifier(button)] = (lock["id"] as? String ?? "_unlock", "button")
        let text = MdShellStyle.label(lock["text"] as? String ?? "", .systemFont(ofSize: 13), MdShellStyle.text)
        text.frame = NSRect(x: 40, y: 14, width: button.frame.minX - 48, height: 18)
        [icon, text, button].forEach(banner.addSubview)
        return banner
    }

    private func groupView(_ group: [String: Any], width: CGFloat, locked: Bool) -> NSView {
        let view = MdFlippedView()
        var y: CGFloat = 0
        if group["header"] != nil || group["action"] != nil {
            if let header = group["header"] as? String {
                let label = MdShellStyle.label(header, .systemFont(ofSize: 13, weight: .semibold), MdShellStyle.text)
                label.frame = NSRect(x: 4, y: 0, width: width - 120, height: 18)
                view.addSubview(label)
            }
            if let action = group["action"] as? [String: Any] {
                let link = MdHotView()
                let label = MdShellStyle.label(action["label"] as? String ?? "", .systemFont(ofSize: 12), MdPalette.accentText)
                let size = ceil(label.fittingSize.width) + 1
                label.frame = NSRect(x: 0, y: 0, width: size, height: 16)
                link.addSubview(label)
                link.frame = NSRect(x: width - 2 - size, y: 1, width: size, height: 16)
                let id = action["id"] as? String ?? ""
                link.onClick = { [weak self] in self?.send(id, ["fields": self?.fieldValues() ?? [:]]) }
                view.addSubview(link)
            }
            y = 26
        }
        // "plain" groups (guide steps) have no card and no separators.
        let plain = group["plain"] as? Bool == true
        let card: MdPaletteView = locked ? MdBlockingView() : MdFlippedView()
        card.wantsLayer = true
        if !plain {
            card.paletteBackground = NSColor(md: 0xFAFAFA)
            card.layer?.cornerRadius = 8
            card.layer?.borderWidth = 0.5
            card.paletteBorder = NSColor(md: 0xEBEBEB)
        }
        var rowY: CGFloat = 0
        let rows = group["rows"] as? [[String: Any]] ?? []
        let labelFont = NSFont.systemFont(ofSize: 13, weight: .medium)
        fieldLabelWidth = rows.filter { $0["t"] as? String == "field" }.reduce(92) { width, row in
            let label = row["label"] as? String ?? ""
            return max(width, ceil((label as NSString).size(withAttributes: [.font: labelFont]).width) + 12)
        }
        for (index, row) in rows.enumerated() {
            if index > 0, !plain {
                let line = MdPaletteView(frame: NSRect(x: 10, y: rowY, width: width - 20, height: hairline))
                line.wantsLayer = true
                line.paletteBackground = NSColor(md: 0xEFEFEF)
                card.addSubview(line)
                rowY += hairline
            }
            let rowView = self.row(row, width: width)
            if row["allowWhileLocked"] as? Bool == true {
                (card as? MdBlockingView)?.unlockedRow = rowView
            }
            rowView.frame.origin = NSPoint(x: 0, y: rowY)
            card.addSubview(rowView)
            rowY += rowView.frame.height
        }
        card.frame = NSRect(x: 0, y: y, width: width, height: rowY)
        if locked { card.alphaValue = 0.55 }
        view.addSubview(card)
        y = card.frame.maxY
        if let footer = group["footer"] as? String, !footer.isEmpty {
            let label = NSTextField(wrappingLabelWithString: footer)
            label.font = .systemFont(ofSize: 11.5)
            label.textColor = MdShellStyle.textMuted
            label.preferredMaxLayoutWidth = width - 8
            let height = ceil(label.fittingSize.height)
            label.frame = NSRect(x: 4, y: y + 7, width: width - 8, height: height)
            view.addSubview(label)
            y = label.frame.maxY
        }
        view.frame.size = NSSize(width: width, height: y)
        return view
    }

    // MARK: Rows (UU Mac: 40-pt rows, 13-pt titles 10 from the card edge)

    private func row(_ row: [String: Any], width: CGFloat) -> NSView {
        switch row["t"] as? String {
        case "field": return fieldRow(row, width: width)
        case "info": return infoRow(row, width: width)
        case "step": return stepRow(row, width: width)
        case "capture": return captureRow(row, width: width)
        case "chips": return chipsRow(row, width: width)
        case "code": return codeRow(row, width: width)
        default: break
        }
        let view = MdFlippedView()
        var trailing: [NSView] = []
        let id = row["id"] as? String ?? ""
        switch row["t"] as? String {
        case "toggle":
            let control: NSControl
            let on: NSControl.StateValue = row["value"] as? Bool == true ? .on : .off
            if #available(macOS 10.15, *) {
                let toggle = NSSwitch()
                toggle.state = on
                control = toggle
            } else {
                let box = NSButton(checkboxWithTitle: "", target: nil, action: nil)
                box.state = on
                control = box
            }
            control.target = self
            control.action = #selector(controlChanged(_:))
            control.isEnabled = row["enabled"] as? Bool ?? true
            control.sizeToFit()
            actions[ObjectIdentifier(control)] = (id, "toggle")
            // Optional icon buttons before the switch (e.g. move up / down).
            trailing = buttons(row["buttons"] as? [[String: Any]] ?? []) + [control]
        case "select":
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.addItems(withTitles: row["options"] as? [String] ?? [])
            popup.selectItem(at: row["index"] as? Int ?? -1)
            popup.target = self
            popup.action = #selector(controlChanged(_:))
            popup.isEnabled = row["enabled"] as? Bool ?? true
            popup.sizeToFit()
            popup.frame.size.width = max(popup.frame.width, 150)
            actions[ObjectIdentifier(popup)] = (id, "select")
            trailing = [popup]
        case "keys":
            let keys = row["keys"] as? [String] ?? []
            if keys.isEmpty {
                let empty = MdShellStyle.label(row["empty"] as? String ?? "", .systemFont(ofSize: 12), MdShellStyle.textMuted)
                empty.sizeToFit()
                trailing.append(empty)
            }
            trailing += keys.map { MdKeycap($0) as NSView }
            trailing += buttons(row["buttons"] as? [[String: Any]] ?? [])
        default:
            trailing = buttons(row["buttons"] as? [[String: Any]] ?? [])
        }
        if let badge = row["badge"] as? String, !badge.isEmpty { trailing.insert(Self.badge(badge), at: 0) }
        let x = place(trailing, in: view, right: width - 10)
        // Optional status icon before the title (wake checks).
        var icon: NSImageView?
        var textX: CGFloat = 10
        if let symbol = row["symbol"] as? String {
            let image = NSImageView(frame: NSRect(x: 12, y: 0, width: 17, height: 17))
            image.image = MdShellStyle.symbol(symbol, 14)
            image.contentTintColor = Self.statusColor(row["symbolColor"] as? String)
            icon = image
            textX = 40
        }
        let textWidth = x - textX - 8
        let muted = row["muted"] as? Bool == true
        let title = NSTextField(wrappingLabelWithString: row["title"] as? String ?? "")
        title.font = .systemFont(ofSize: 13, weight: muted ? .regular : .medium)
        title.textColor = muted ? MdShellStyle.textMuted : MdShellStyle.text
        title.isSelectable = false
        title.preferredMaxLayoutWidth = textWidth
        let titleHeight = ceil(title.fittingSize.height)
        var textHeight = titleHeight
        var desc: NSTextField?
        if let text = row["desc"] as? String, !text.isEmpty {
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = .systemFont(ofSize: 11)
            label.textColor = MdShellStyle.textMuted
            label.isSelectable = false
            label.preferredMaxLayoutWidth = textWidth
            textHeight += 3 + ceil(label.fittingSize.height)
            desc = label
        }
        let height = max(40, textHeight + 16)
        var ty = (height - textHeight) / 2
        title.frame = NSRect(x: textX, y: ty, width: textWidth, height: titleHeight)
        view.addSubview(title)
        if let icon = icon {
            icon.frame.origin.y = ty + round((min(titleHeight, 18) - 17) / 2)
            view.addSubview(icon)
        }
        if let desc = desc {
            ty += titleHeight + 3
            desc.frame = NSRect(x: textX, y: ty, width: textWidth, height: ceil(desc.fittingSize.height))
            view.addSubview(desc)
        }
        center(trailing, height: height)
        view.frame.size = NSSize(width: width, height: height)
        return view
    }

    private static func statusColor(_ name: String?) -> NSColor {
        switch name {
        case "ok": return NSColor(md: 0x2E9F5B)
        case "warn": return NSColor(md: 0xE08A1E)
        case "error": return NSColor(md: 0xE63E2A)
        default: return MdShellStyle.textMuted
        }
    }

    /// A small accent chip (e.g. 可自动修复).
    private static func badge(_ text: String) -> NSView {
        let label = MdShellStyle.label(text, .systemFont(ofSize: 10.5), MdPalette.accentText)
        let width = ceil(label.fittingSize.width) + 10
        let chip = MdPaletteView(frame: NSRect(x: 0, y: 0, width: width, height: 18))
        chip.wantsLayer = true
        chip.layer?.cornerRadius = 4
        chip.paletteBackground = MdShellStyle.accentSoft
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 2, width: width, height: 14)
        chip.addSubview(label)
        return chip
    }

    /// Adds [controls] right to left ending at [right], 8 apart (4 between
    /// keycaps); returns the left edge.
    private func place(_ controls: [NSView], in view: NSView, right: CGFloat) -> CGFloat {
        var x = right
        for control in controls.reversed() {
            x -= control.frame.width
            control.frame.origin.x = x
            view.addSubview(control)
            x -= control is MdKeycap ? 4 : 8
        }
        return x
    }

    private func center(_ controls: [NSView], height: CGFloat) {
        for control in controls { control.frame.origin.y = round((height - control.frame.height) / 2) }
    }

    /// Row buttons: text buttons, or borderless icon buttons ("symbol").
    func buttons(_ specs: [[String: Any]]) -> [NSView] {
        specs.map { spec in
            let button: NSButton
            if let symbol = spec["symbol"] as? String {
                button = NSButton(image: MdShellStyle.symbol(symbol, 12) ?? NSImage(), target: self,
                                  action: #selector(controlChanged(_:)))
                button.isBordered = false
                button.contentTintColor = MdShellStyle.textMuted
                button.toolTip = spec["label"] as? String
                button.setAccessibilityLabel(button.toolTip)
                button.frame.size = NSSize(width: 22, height: 22)
            } else {
                button = NSButton(title: spec["label"] as? String ?? "", target: self,
                                  action: #selector(controlChanged(_:)))
                button.bezelStyle = .rounded
                if spec["primary"] as? Bool == true { button.bezelColor = MdShellStyle.accent }
                button.sizeToFit()
            }
            button.isEnabled = spec["enabled"] as? Bool ?? true
            actions[ObjectIdentifier(button)] = (spec["id"] as? String ?? "", "button")
            return button
        }
    }

    /// A numbered guide step: title, description and an optional code block
    /// with a copy button (its id is "copy").
    private func stepRow(_ row: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView()
        let badge = MdPaletteView(frame: NSRect(x: 2, y: 9, width: 22, height: 22))
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 11
        badge.paletteBackground = MdShellStyle.accent
        let number = MdShellStyle.label("\(row["n"] as? Int ?? 0)", .systemFont(ofSize: 12, weight: .semibold), .white)
        number.alignment = .center
        number.frame = NSRect(x: 0, y: 3, width: 22, height: 16)
        badge.addSubview(number)
        view.addSubview(badge)
        let textX: CGFloat = 36
        let textWidth = width - textX - 2
        var y: CGFloat = 10
        func text(_ string: String, _ font: NSFont, _ color: NSColor, gap: CGFloat) {
            guard !string.isEmpty else { return }
            let label = NSTextField(wrappingLabelWithString: string)
            label.font = font
            label.textColor = color
            label.isSelectable = false
            label.preferredMaxLayoutWidth = textWidth
            let height = ceil(label.fittingSize.height)
            label.frame = NSRect(x: textX, y: y, width: textWidth, height: height)
            view.addSubview(label)
            y += height + gap
        }
        text(row["title"] as? String ?? "", .systemFont(ofSize: 13.5, weight: .semibold), MdShellStyle.text, gap: 4)
        text(row["desc"] as? String ?? "", .systemFont(ofSize: 12.5), MdShellStyle.textSecondary, gap: 0)
        if let code = row["code"] as? String, !code.isEmpty {
            y += 8
            let box = MdFlippedView()
            box.wantsLayer = true
            box.paletteBackground = NSColor(md: 0xF4F5F7)
            box.layer?.cornerRadius = 8
            box.layer?.borderWidth = 0.5
            box.paletteBorder = NSColor(md: 0xE5E6EB)
            let label = NSTextField(wrappingLabelWithString: code)
            if #available(macOS 10.15, *) {
                label.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            } else {
                label.font = .userFixedPitchFont(ofSize: 12)
            }
            label.textColor = MdShellStyle.text
            label.isSelectable = true
            label.preferredMaxLayoutWidth = textWidth - 12 - 40
            let height = ceil(label.fittingSize.height)
            label.frame = NSRect(x: 12, y: 10, width: textWidth - 12 - 40, height: height)
            box.addSubview(label)
            box.frame = NSRect(x: textX, y: y, width: textWidth, height: height + 20)
            if let copy = buttons([["id": row["copy"] as? String ?? "", "symbol": "doc.on.doc",
                                    "label": row["copyLabel"] as? String ?? ""]]).first {
                copy.frame.origin = NSPoint(x: textWidth - 30, y: 6)
                box.addSubview(copy)
            }
            view.addSubview(box)
            y = box.frame.maxY
        }
        view.frame.size = NSSize(width: width, height: y + 12)
        return view
    }

    /// Label / value (selectable) / trailing buttons, e.g. 设备信息.
    /// UU's rule chips under an input (自定义验证码: 8-16个字符 · 数字 ·
    /// 字母): small rounded tags, blue once satisfied ("on"), grey before.
    private func chipsRow(_ row: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView()
        var x: CGFloat = 10
        for chip in row["chips"] as? [[String: Any]] ?? [] {
            let on = chip["on"] as? Bool == true
            let label = MdShellStyle.label(chip["text"] as? String ?? "", .systemFont(ofSize: 11),
                                           on ? MdPalette.accentText : NSColor(md: 0x9A9DA3))
            let textWidth = ceil(label.fittingSize.width)
            let tag = MdFlippedView(frame: NSRect(x: x, y: 2, width: textWidth + 12, height: 18))
            tag.wantsLayer = true
            tag.layer?.cornerRadius = 4
            tag.paletteBackground = (on ? MdShellStyle.accentSoft : NSColor(md: 0xF0F1F3))
            label.frame = NSRect(x: 6, y: 1, width: textWidth, height: 16)
            tag.addSubview(label)
            view.addSubview(tag)
            x = tag.frame.maxX + 6
        }
        view.frame.size = NSSize(width: width, height: 24)
        return view
    }

    /// A large selectable code (30-pt bold, tabular digits), centred; use in
    /// a "plain" group.
    private func codeRow(_ row: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView()
        let label = NSTextField(labelWithString: row["code"] as? String ?? "")
        label.isSelectable = true
        label.alignment = .center
        label.font = .monospacedDigitSystemFont(ofSize: 30, weight: .bold)
        label.textColor = MdShellStyle.text
        let kern: [NSAttributedString.Key: Any] = [
            .kern: 2, .font: label.font as Any, .foregroundColor: MdShellStyle.text,
        ]
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        var attrs = kern
        attrs[.paragraphStyle] = paragraph
        label.attributedStringValue = NSAttributedString(string: row["code"] as? String ?? "", attributes: attrs)
        label.frame = NSRect(x: 0, y: 8, width: width, height: 38)
        view.addSubview(label)
        view.frame.size = NSSize(width: width, height: 54)
        return view
    }

    private func infoRow(_ row: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView()
        let trailing = buttons(row["buttons"] as? [[String: Any]] ?? [])
        let x = place(trailing, in: view, right: width - 10)
        let label = MdShellStyle.label(row["label"] as? String ?? "", .systemFont(ofSize: 13), MdShellStyle.textMuted)
        let value = NSTextField(wrappingLabelWithString: row["value"] as? String ?? "")
        value.font = .systemFont(ofSize: 13)
        value.textColor = row["color"] as? String == "online" ? MdShellStyle.online : MdShellStyle.text
        let valueWidth = x - 106 - 4
        value.preferredMaxLayoutWidth = valueWidth
        let valueHeight = ceil(value.fittingSize.height)
        let height = max(40, valueHeight + 20)
        label.frame = NSRect(x: 14, y: (height - 18) / 2, width: 88, height: 18)
        value.frame = NSRect(x: 106, y: (height - valueHeight) / 2, width: valueWidth, height: valueHeight)
        view.addSubview(label)
        view.addSubview(value)
        center(trailing, height: height)
        view.frame.size = NSSize(width: width, height: height)
        return view
    }

    /// Shortcut recorder: the pressed keys as big caps in a box ("caps", or
    /// "empty" text), then a status line ("status", "symbol", "symbolColor").
    private func captureRow(_ row: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 110))
        let caps = row["caps"] as? [String] ?? []
        let box = MdPaletteView(frame: NSRect(x: 0, y: 0, width: width, height: 72))
        box.wantsLayer = true
        box.layer?.cornerRadius = 10
        box.paletteBackground = MdPalette.surface
        box.layer?.borderWidth = caps.isEmpty ? 1 : 1.5
        box.paletteBorder = (caps.isEmpty ? NSColor(md: 0xE4E6EA) : MdShellStyle.accent)
        view.addSubview(box)
        if caps.isEmpty {
            let label = MdShellStyle.label(row["empty"] as? String ?? "", .systemFont(ofSize: 14), MdShellStyle.textMuted)
            label.alignment = .center
            label.frame = NSRect(x: 10, y: 26, width: width - 20, height: 20)
            box.addSubview(label)
        } else {
            let views = caps.map { cap -> NSView in
                let cell = MdPaletteView()
                cell.wantsLayer = true
                cell.layer?.cornerRadius = 7
                cell.paletteBackground = MdShellStyle.accentSoft
                let label = MdShellStyle.label(cap, .systemFont(ofSize: 16, weight: .semibold), MdPalette.accentText)
                label.alignment = .center
                let w = max(34, ceil(label.fittingSize.width) + 20)
                label.frame = NSRect(x: 0, y: 7, width: w, height: 20)
                cell.addSubview(label)
                cell.frame.size = NSSize(width: w, height: 34)
                return cell
            }
            let total = views.reduce(CGFloat(0)) { $0 + $1.frame.width } + CGFloat(views.count - 1) * 6
            var x = (width - total) / 2
            for cell in views {
                cell.frame.origin = NSPoint(x: x, y: 19)
                box.addSubview(cell)
                x += cell.frame.width + 6
            }
        }
        var textX: CGFloat = 2
        let color = Self.statusColor(row["symbolColor"] as? String)
        if let symbol = row["symbol"] as? String {
            let image = NSImageView(frame: NSRect(x: 2, y: 84, width: 15, height: 15))
            image.image = MdShellStyle.symbol(symbol, 12)
            image.contentTintColor = color
            view.addSubview(image)
            textX = 22
        }
        let status = MdShellStyle.label(row["status"] as? String ?? "", .systemFont(ofSize: 12), color)
        status.lineBreakMode = .byTruncatingTail
        status.frame = NSRect(x: textX, y: 83, width: width - textX, height: 17)
        view.addSubview(status)
        return view
    }

    private func fieldRow(_ row: [String: Any], width: CGFloat) -> NSView {
        let view = MdFlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 38))
        // Without a label the field fills the row.
        let text = row["label"] as? String ?? ""
        let fieldX: CGFloat = text.isEmpty ? 10 : 14 + fieldLabelWidth
        if !text.isEmpty {
            let label = MdShellStyle.label(text, .systemFont(ofSize: 13, weight: .medium), MdShellStyle.text)
            label.frame = NSRect(x: 14, y: 10, width: fieldLabelWidth, height: 18)
            view.addSubview(label)
        }
        let id = row["id"] as? String ?? ""
        let rev = row["rev"] as? String ?? ""
        let secure = row["secure"] as? Bool == true
        var entry = fields[id]
        if entry == nil || (entry!.field is NSSecureTextField) != secure {
            let field = secure ? NSSecureTextField() : NSTextField()
            field.bezelStyle = .roundedBezel
            field.font = .systemFont(ofSize: 13)
            field.stringValue = row["value"] as? String ?? ""
            entry = (field, rev)
        } else if entry!.rev != rev {
            entry!.field.stringValue = row["value"] as? String ?? ""
            entry!.rev = rev
        }
        let field = entry!.field
        fields[id] = entry
        field.isEnabled = row["enabled"] as? Bool != false
        field.placeholderString = row["placeholder"] as? String
        field.setAccessibilityLabel(text.isEmpty ? field.placeholderString : text)
        field.delegate = self
        limits[ObjectIdentifier(field)] = (id, (row["maxLength"] as? NSNumber)?.intValue ?? 0,
                                           row["live"] as? Bool == true)
        var right = width - (text.isEmpty ? 10 : 14)
        // A clickable picture after the field (the register captcha):
        // "image" base64 PNG, else "imageText"; a click sends "imageId".
        if row["image"] != nil || row["imageText"] != nil {
            let button = MdPaletteButton(title: "", target: self, action: #selector(controlChanged(_:)))
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 5
            button.paletteBackground = NSColor(md: 0xF4F5F7)
            button.layer?.borderWidth = 1
            button.paletteBorder = NSColor(md: 0xE4E6EA)
            if let b64 = row["image"] as? String, let data = Data(base64Encoded: b64),
               let image = NSImage(data: data) {
                image.size = NSSize(width: 96, height: 28)
                button.image = image
                button.imagePosition = .imageOnly
            } else {
                button.attributedTitle = NSAttributedString(string: row["imageText"] as? String ?? "", attributes: [
                    .font: NSFont.systemFont(ofSize: 12), .foregroundColor: MdPalette.accentText])
            }
            button.toolTip = row["imageTip"] as? String
            button.isEnabled = row["imageEnabled"] as? Bool ?? true
            button.frame = NSRect(x: right - 100, y: 4, width: 100, height: 30)
            actions[ObjectIdentifier(button)] = (row["imageId"] as? String ?? "", "button")
            view.addSubview(button)
            right -= 108
        }
        field.frame = NSRect(x: fieldX, y: 8, width: right - fieldX, height: 22)
        view.addSubview(field)
        return view
    }
}

/// 设置 as a real preferences window: toolbar tabs, grouped cards of native
/// controls. Flutter sends each tab as a form ("settingsShow"/"settingsUpdate")
/// and runs what comes back ("settingsEvent" {id, value}).
final class MdSettingsWindow: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    static private(set) var shared: MdSettingsWindow?
    private weak var channel: FlutterMethodChannel?
    private var state: [String: Any] = [:]
    private let scroll = NSScrollView()
    private let content = MdFlippedView()
    private let form = MdForm()
    private var tab = ""
    private static let width: CGFloat = 640
    private static let generalHeightKey = "MdSettingsGeneralHeight"

    /// Only the engine that opened the window drives it while it shows.
    static func owned(by channel: FlutterMethodChannel) -> Bool {
        // Until windowWillClose drops the controller (also while minimized).
        guard let owner = shared?.channel else { return true }
        return owner === channel
    }

    static func close(ownedBy channel: FlutterMethodChannel) {
        guard let controller = shared, controller.channel === channel else { return }
        controller.window?.close()
    }

    static func show(_ state: [String: Any], channel: FlutterMethodChannel, parent: NSWindow?) {
        let controller = shared ?? MdSettingsWindow()
        shared = controller
        controller.channel = channel
        let first = controller.window?.isVisible != true
        controller.update(state)
        if first, let window = controller.window {
            if #available(macOS 11, *), window.contentViewController is MdSwiftSettingsController {
                MdSwiftSettingsController.configure(window, screen: parent?.screen)
            } else if let parent = parent {
                let frame = parent.frame
                window.setFrameTopLeftPoint(NSPoint(x: frame.midX - window.frame.width / 2, y: frame.maxY - 60))
            } else {
                window.center()
            }
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 480),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.backgroundColor = MdPalette.surface
        super.init(window: window)
        window.delegate = self
        if #available(macOS 11, *), MdShellController.swiftUIPages {
            window.contentViewController = MdSwiftSettingsController(
                send: { [weak self] id, value in self?.send(id, value) },
                back: { [weak self] in self?.window?.performClose(nil) }
            )
            return
        }
        form.send = { [weak self] id, value in self?.send(id, value) }
        let toolbar = NSToolbar(identifier: "MdSettingsToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        if #available(macOS 11.0, *) { window.toolbarStyle = .preference }
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = content
        window.contentView = scroll
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private var tabs: [[String: Any]] { state["tabs"] as? [[String: Any]] ?? [] }

    func update(_ state: [String: Any]) {
        if #available(macOS 11, *), let window = window,
           let swiftSettings = window.contentViewController as? MdSwiftSettingsController {
            if self.state["nativeCoreSettingsGrant"] as? Bool == true,
               state["nativeCoreSettingsGrant"] as? Bool != true {
                MdFormSheet.close(in: window)
                MdNativeAlert.dismiss(in: window, ids: nil)
            }
            self.state = state
            window.title = state["title"] as? String ?? ""
            swiftSettings.update(state)
            return
        }
        if form.deferRender(in: window, { [weak self] in self?.update(state) }) { return }
        if MdPressGuard.hold(self, { [weak self] in self?.update(state) }) { return }
        if self.state["nativeCoreSettingsGrant"] as? Bool == true,
           state["nativeCoreSettingsGrant"] as? Bool != true, let window = window {
            MdFormSheet.close(in: window)
            MdNativeAlert.dismiss(in: window, ids: nil)
        }
        let oldTabs = tabs.map { $0["id"] as? String ?? "" }
        self.state = state
        let newTabs = tabs.map { $0["id"] as? String ?? "" }
        if let toolbar = window?.toolbar, oldTabs != newTabs {
            while !toolbar.items.isEmpty { toolbar.removeItem(at: 0) }
            for (index, id) in newTabs.enumerated() {
                toolbar.insertItem(withItemIdentifier: NSToolbarItem.Identifier(id), at: index)
            }
        }
        let current = state["tab"] as? String ?? ""
        let switched = current != tab
        tab = current
        window?.toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(current)
        window?.title = tabs.first { $0["id"] as? String == current }?["label"] as? String
            ?? state["title"] as? String ?? ""
        let start = CACurrentMediaTime()
        rebuild(resize: switched)
        MdPressGuard.logSlow("settings", since: start)
    }

    // MARK: Toolbar

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        tabs.map { NSToolbarItem.Identifier($0["id"] as? String ?? "") }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let tab = tabs.first(where: { $0["id"] as? String == id.rawValue }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = tab["label"] as? String ?? ""
        item.image = MdShellStyle.symbol(tab["symbol"] as? String ?? "gearshape", 17)
        item.target = self
        item.action = #selector(tabClicked(_:))
        return item
    }

    @objc private func tabClicked(_ sender: NSToolbarItem) {
        send("_tab", sender.itemIdentifier.rawValue)
    }

    func windowWillClose(_ notification: Notification) {
        if state["nativeCoreSettingsGrant"] as? Bool == true || MdShellController.swiftUIPages,
           let window = window {
            MdFormSheet.close(in: window)
            MdNativeAlert.dismiss(in: window, ids: nil)
        }
        send("_closed")
        MdSettingsWindow.shared = nil
    }

    private func send(_ id: String, _ value: Any? = nil) {
        var args: [String: Any] = ["id": id]
        if let value = value { args["value"] = value }
        channel?.invokeMethod("settingsEvent", arguments: args)
    }

    private func rebuild(resize: Bool) {
        let restore = form.begin(in: window)
        content.subviews.forEach { $0.removeFromSuperview() }
        let width = Self.width
        let bottom = form.render(state["groups"] as? [[String: Any]] ?? [], lock: state["lock"] as? [String: Any],
                                 in: content, x: 20, y: 16, width: width - 40)
        let height = bottom + 10
        // Every tab uses the 常规 (first) page's height, remembered across
        // launches; taller pages scroll, and a shorter page still fills the
        // clip view so it stays at the top.
        let defaults = UserDefaults.standard
        if tab == tabs.first?["id"] as? String {
            defaults.set(Double(height), forKey: Self.generalHeightKey)
        }
        let general = defaults.double(forKey: Self.generalHeightKey)
        let visible = window?.screen?.visibleFrame.height ?? 800
        let target = max(min(general > 0 ? CGFloat(general) : 520, visible - 120), 160)
        let resizing = resize || window?.isVisible != true
        let shown = resizing ? target : scroll.contentSize.height
        content.frame = NSRect(x: 0, y: 0, width: width, height: max(height, shown))
        restore()
        guard let window = window else { return }
        window.recalculateKeyViewLoop()
        if resizing {
            var frame = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width, height: target))
            frame.origin.x = window.frame.minX
            frame.origin.y = window.frame.maxY - frame.height
            window.setFrame(frame, display: true, animate: window.isVisible)
            content.scroll(.zero)
        }
    }
}

/// A form as a sheet on the main window ("sheetShow"/"sheetUpdate"/
/// "sheetClose"): title, optional message, groups, an error line and a row
/// of buttons (the "primary" one answers Return, the "cancel" one Esc;
/// "leading" ones sit on the left). Clicks come back as "sheetEvent"
/// {sheet, id, value}; Flutter decides when it closes. A sheet replaced by
/// another, or whose window goes away, reports "_closed".
final class MdFormSheet: NSObject {
    /// Open sheets by token: at most one per parent window, any number of
    /// windows (each window's engine has its own channel and tokens).
    static private var sheets: [String: MdFormSheet] = [:]
    private weak var channel: FlutterMethodChannel?
    private weak var parent: NSWindow?
    fileprivate let panel: NSWindow
    fileprivate let content = MdFlippedView()
    fileprivate var updateView: MdUpdateSheetView?
    private let form = MdForm()
    private let scroll = NSScrollView()
    private var state: [String: Any] = [:]
    private var token = ""          // registry key
    private var dartToken: Any = ""  // what Flutter sent

    static func show(_ state: [String: Any], channel: FlutterMethodChannel, parent: NSWindow?) -> Bool {
        // "parent": "settings" puts the sheet on the native settings window.
        var parent = parent
        if state["parent"] as? String == "settings" {
            guard let window = MdSettingsWindow.shared?.window, window.isVisible else { return false }
            parent = window
        }
        guard let parent = parent else { return false }
        if state["replaceExisting"] as? Bool == false, parent.attachedSheet != nil { return false }
        // A newer sheet on the same window replaces the old one.
        close(in: parent)
        let sheet = MdFormSheet(channel: channel, parent: parent)
        sheet.token = key(channel, state["sheet"])
        sheet.dartToken = state["sheet"] ?? ""
        if state["opaqueSurface"] as? Bool == true {
            sheet.content.wantsLayer = true
            sheet.content.paletteBackground = MdPalette.surface
        }
        sheets[sheet.token] = sheet
        sheet.update(state)
        parent.beginSheet(sheet.panel) { [weak sheet] _ in
            guard let sheet = sheet, MdFormSheet.sheets[sheet.token] === sheet else { return }
            // Ended from outside (e.g. the window closed).
            MdFormSheet.sheets[sheet.token] = nil
            sheet.setCapture(false)
            sheet.send("_closed")
        }
        return true
    }

    static func close(in window: NSWindow) {
        for sheet in Array(sheets.values) where sheet.parent === window { sheet.close(notify: true) }
    }

    static func dismissRemoteForm(in window: NSWindow) -> Bool {
        guard let sheet = sheets.values.first(where: {
            $0.parent === window && $0.state["remoteSessionID"] is String
        }) else { return false }
        sheet.close(notify: true)
        return true
    }

    /// Updates the sheet the state's token names (ignored once it closed).
    static func update(_ state: [String: Any], channel: FlutterMethodChannel) {
        guard let sheet = sheets[key(channel, state["sheet"])] else { return }
        sheet.update(state)
    }

    static func close(_ token: Any?, channel: FlutterMethodChannel) {
        guard let sheet = sheets[key(channel, token)] else { return }
        sheet.close(notify: false)
    }

    /// Registry key: the engine's channel plus its token.
    private static func key(_ channel: FlutterMethodChannel, _ token: Any?) -> String {
        "\(ObjectIdentifier(channel).hashValue):\(token ?? "")"
    }

    private init(channel: FlutterMethodChannel, parent: NSWindow) {
        self.channel = channel
        self.parent = parent
        panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 200), styleMask: [.titled],
                         backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = MdPalette.surface
        super.init()
        panel.contentView = content
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        form.send = { [weak self] id, value in self?.send(id, value) }
    }

    /// With "capture": true every key press goes to Flutter as a "key" event
    /// ({keyCode, chars, mods}) instead of the controls; Esc still cancels.
    private var monitor: Any?

    private func setCapture(_ on: Bool) {
        if on, monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
                guard let self = self, event.window === self.panel else { return event }
                if event.type == .keyDown && event.keyCode == 53 { return event } // Esc
                if event.type == .keyDown && event.isARepeat { return nil }
                let flags = event.modifierFlags
                var mods: [String] = []
                if flags.contains(.command) { mods.append("cmd") }
                if flags.contains(.control) { mods.append("ctrl") }
                if flags.contains(.option) { mods.append("alt") }
                if flags.contains(.shift) { mods.append("shift") }
                var value: [String: Any] = ["mods": mods]
                if event.type == .keyDown {
                    value["keyCode"] = Int(event.keyCode)
                    value["chars"] = event.charactersIgnoringModifiers ?? ""
                }
                self.send("key", value)
                return nil
            }
        } else if !on, let m = monitor {
            NSEvent.removeMonitor(m)
            monitor = nil
        }
    }

    private func close(notify: Bool) {
        setCapture(false)
        if MdFormSheet.sheets[token] === self { MdFormSheet.sheets[token] = nil }
        if notify { send("_closed") }
        // An alert on top of the form goes first (it replies -1).
        if let child = panel.attachedSheet { panel.endSheet(child, returnCode: .abort) }
        if panel.sheetParent != nil { parent?.endSheet(panel) }
    }

    fileprivate func sendEvent(_ id: String) { send(id) }

    private func send(_ id: String, _ value: Any? = nil) {
        var args: [String: Any] = ["sheet": dartToken, "id": id]
        if let value = value { args["value"] = value }
        channel?.invokeMethod("sheetEvent", arguments: args)
    }

    func update(_ state: [String: Any]) {
        if form.deferRender(in: panel, { [weak self] in self?.update(state) }) { return }
        if MdPressGuard.hold(self, { [weak self] in self?.update(state) }) { return }
        self.state = state
        setCapture(state["capture"] as? Bool == true)
        if #available(macOS 11, *), MdShellController.swiftUIPages, let dialog = MdSwiftDialogKind(state) {
            renderSwiftDialog(dialog, state: state)
            return
        }
        if let update = state["update"] as? [String: Any] {
            renderUpdate(update, buttons: state["buttons"] as? [[String: Any]] ?? [])
            return
        }
        updateView = nil
        let restore = form.begin(in: panel)
        content.subviews.forEach { $0.removeFromSuperview() }
        let preferredWidth = CGFloat((state["width"] as? NSNumber)?.doubleValue ?? 420)
        let width = state["fitParent"] as? Bool == true
            ? min(preferredWidth, parent?.contentLayoutRect.width ?? preferredWidth)
            : preferredWidth
        let inner = width - 40
        var y: CGFloat = 20
        if let title = state["title"] as? String, !title.isEmpty {
            let label = MdShellStyle.label(title, .systemFont(ofSize: 15, weight: .semibold), MdShellStyle.text)
            let titleWidth = min(ceil(label.fittingSize.width) + 2, inner - 24)
            label.frame = NSRect(x: 20, y: y, width: titleWidth, height: 20)
            content.addSubview(label)
            if state["busy"] as? Bool == true {
                let spinner = NSProgressIndicator(frame: NSRect(x: 20 + titleWidth + 8, y: y + 2, width: 16, height: 16))
                spinner.style = .spinning
                spinner.controlSize = .small
                spinner.startAnimation(nil)
                content.addSubview(spinner)
            }
            y += 32
        }
        if let message = state["message"] as? String, !message.isEmpty {
            let label = NSTextField(wrappingLabelWithString: message)
            label.font = .systemFont(ofSize: 12)
            label.textColor = MdShellStyle.textSecondary
            label.preferredMaxLayoutWidth = inner
            let height = ceil(label.fittingSize.height)
            label.frame = NSRect(x: 20, y: y, width: inner, height: height)
            content.addSubview(label)
            y += height + 12
        }
        // The groups scroll when taller than "maxHeight" (keeping the position).
        let body = MdFlippedView()
        let bodyHeight = max(0, form.render(state["groups"] as? [[String: Any]] ?? [], lock: nil, in: body,
                                            x: 0, y: 0, width: inner) - 10)
        body.frame = NSRect(x: 0, y: 0, width: inner, height: bodyHeight)
        let maxBody = CGFloat((state["maxHeight"] as? NSNumber)?.doubleValue ?? 480)
        if bodyHeight > maxBody {
            let offset = scroll.documentView == nil ? .zero : scroll.contentView.bounds.origin
            scroll.frame = NSRect(x: 20, y: y, width: inner, height: maxBody)
            scroll.documentView = body
            body.scroll(offset)
            content.addSubview(scroll)
            y += maxBody
        } else {
            body.frame.origin = NSPoint(x: 20, y: y)
            content.addSubview(body)
            y += bodyHeight
        }
        if let error = state["error"] as? String, !error.isEmpty {
            let label = NSTextField(wrappingLabelWithString: error)
            label.font = .systemFont(ofSize: 12)
            label.textColor = .systemRed
            label.preferredMaxLayoutWidth = inner
            let height = ceil(label.fittingSize.height)
            label.frame = NSRect(x: 22, y: y + 8, width: inner - 2, height: height)
            content.addSubview(label)
            y = label.frame.maxY
        }
        y += 20
        let specs = state["buttons"] as? [[String: Any]] ?? []
        let buttons = form.buttons(specs)
        var right = width - 20, left: CGFloat = 20, rowHeight: CGFloat = 0
        for (spec, button) in zip(specs, buttons).reversed() where spec["leading"] as? Bool != true {
            guard let button = button as? NSButton else { continue }
            if spec["cancel"] as? Bool == true { button.keyEquivalent = "\u{1b}" }
            if spec["primary"] as? Bool == true {
                // While capturing, Return is a key to record, not "save".
                let capturing = state["capture"] as? Bool == true
                button.keyEquivalent = capturing ? "" : "\r"
                button.bezelColor = capturing ? .controlAccentColor : nil
            }
            button.frame.size.width = max(button.frame.width, 80)
            right -= button.frame.width
            button.frame.origin = NSPoint(x: right, y: y)
            right -= 10
            rowHeight = max(rowHeight, button.frame.height)
            content.addSubview(button)
        }
        for (spec, button) in zip(specs, buttons) where spec["leading"] as? Bool == true {
            button.frame.origin = NSPoint(x: left, y: y)
            left += button.frame.width + 10
            rowHeight = max(rowHeight, button.frame.height)
            content.addSubview(button)
        }
        y += rowHeight + 18
        restore()
        var frame = panel.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width, height: y))
        frame.origin.x = panel.frame.minX - (frame.width - panel.frame.width) / 2
        frame.origin.y = panel.frame.maxY - frame.height
        panel.setFrame(frame, display: true, animate: panel.isVisible)
        content.frame = NSRect(x: 0, y: 0, width: width, height: y)
        panel.recalculateKeyViewLoop()
        if !panel.isVisible || panel.firstResponder === panel,
           let first = content.firstTextField() {
            panel.makeFirstResponder(first)
        }
    }
}

extension MdFormSheet {
    @available(macOS 11, *)
    fileprivate func renderSwiftDialog(_ kind: MdSwiftDialogKind, state: [String: Any]) {
        if let host = content.subviews.first as? MdSwiftDialogHost, host.kind == kind {
            host.model.state = state
            return
        }
        updateView = nil
        content.subviews.forEach { $0.removeFromSuperview() }
        let host = MdSwiftDialogHost(kind: kind, state: state) { [weak self] id, value in
            guard let self = self, Self.sheets[self.token] === self else { return }
            self.send(id, value)
        }
        let bounds = NSRect(origin: .zero, size: kind.size)
        var frame = panel.frameRect(forContentRect: bounds)
        frame.origin.x = panel.frame.midX - frame.width / 2
        frame.origin.y = panel.frame.maxY - frame.height
        panel.setFrame(frame, display: true, animate: panel.isVisible)
        content.frame = bounds
        content.addSubview(host)
        panel.recalculateKeyViewLoop()
    }

    /// The UU new-version layout (MdUpdateSheetView), kept across updates so
    /// the notes keep their scroll position while the download runs.
    fileprivate func renderUpdate(_ update: [String: Any], buttons: [[String: Any]]) {
        let view: MdUpdateSheetView
        if let existing = updateView, existing.superview === content {
            view = existing
        } else {
            content.subviews.forEach { $0.removeFromSuperview() }
            view = MdUpdateSheetView(frame: .zero)
            view.send = { [weak self] id in self?.sendEvent(id) }
            content.addSubview(view)
            updateView = view
        }
        view.render(update, buttons: buttons)
        let size = MdUpdateSheetView.size
        var frame = panel.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin.x = panel.frame.minX - (frame.width - panel.frame.width) / 2
        frame.origin.y = panel.frame.maxY - frame.height
        if frame != panel.frame { panel.setFrame(frame, display: true, animate: panel.isVisible) }
        content.frame = NSRect(origin: .zero, size: size)
        view.frame = content.bounds
        panel.recalculateKeyViewLoop()
    }
}

private extension NSView {
    func firstTextField() -> NSTextField? {
        for view in subviews {
            if let field = view as? NSTextField, field.isEditable { return field }
            if let field = view.firstTextField() { return field }
        }
        return nil
    }
}

/// A view that keeps clicks from the (locked, dimmed) controls inside it.
private final class MdBlockingView: MdPaletteView {
    weak var unlockedRow: NSView?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard frame.contains(point) else { return nil }
        if let row = unlockedRow, let hit = super.hitTest(point), hit.isDescendant(of: row) {
            return hit
        }
        return self
    }
}

/// A shortcut key cap (accent soft, 12-pt semibold, 22 high).
private final class MdKeycap: MdPaletteView {
    init(_ cap: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        paletteBackground = MdShellStyle.accentSoft
        let label = MdShellStyle.label(cap, .systemFont(ofSize: 12, weight: .semibold), MdPalette.accentText)
        label.alignment = .center
        let width = max(24, ceil(label.fittingSize.width) + 12)
        label.frame = NSRect(x: 0, y: 3, width: width, height: 16)
        addSubview(label)
        frame.size = NSSize(width: width, height: 22)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}
