
// MARK: - Update sheet (UU macOS 「新版本已准备好」 layout)

/// The new-version sheet: 640×480, a pale blue → lavender header wash, a
/// rocket with the title and subtitle, the release notes in a grey panel,
/// an optional download bar, then a divider and 118×36 buttons on the right
/// with a note on the left. MdFormSheet renders it when the state carries
/// "update": {title, subtitle, notes: [{k: h|b|p|gap, t, i}], progress?,
/// progressText?, note?, noteTone?: warn, spinner?}; buttons use the usual
/// {id, label, primary, cancel} specs and come back as sheet events.
final class MdUpdateSheetView: MdPaletteView {
    override var isFlipped: Bool { true }
    static let size = NSSize(width: 640, height: 480)

    var send: ((String) -> Void)?
    private let notesScroll = NSScrollView()
    private let notesText = NSTextView()
    private var shownNotes: [[String: Any]]?
    private var buttonIds: [ObjectIdentifier: String] = [:]

    override init(frame: NSRect) {
        super.init(frame: NSRect(origin: .zero, size: MdUpdateSheetView.size))
        notesScroll.drawsBackground = false
        notesScroll.hasVerticalScroller = true
        notesScroll.autohidesScrollers = true
        notesScroll.borderType = .noBorder
        notesText.drawsBackground = false
        notesText.isEditable = false
        notesText.isSelectable = true
        notesText.textContainerInset = NSSize(width: 18, height: 14)
        notesText.isVerticallyResizable = true
        notesText.isHorizontallyResizable = false
        notesText.autoresizingMask = [.width]
        notesText.textContainer?.widthTracksTextView = true
        notesScroll.documentView = notesText
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func render(_ u: [String: Any], buttons specs: [[String: Any]]) {
        subviews.forEach { if $0 !== notesPanel { $0.removeFromSuperview() } }
        buttonIds = [:]
        let width = MdUpdateSheetView.size.width, height = MdUpdateSheetView.size.height
        let wash = MdUpdateWash(frame: bounds)
        addSubview(wash, positioned: .below, relativeTo: nil)

        // Header: rocket (80×100) at 48,44; title and subtitle centred beside it.
        addSubview(MdRocketView(frame: NSRect(x: 48, y: 44, width: 80, height: 100)))
        let textX: CGFloat = 48 + 80 + 10, textWidth = width - textX - 40
        let title = MdShellStyle.label(u["title"] as? String ?? "", .systemFont(ofSize: 18, weight: .semibold), MdPalette.text)
        let subtitle = NSTextField(wrappingLabelWithString: u["subtitle"] as? String ?? "")
        subtitle.font = .systemFont(ofSize: 13.5)
        subtitle.textColor = MdUpdateSheetView.note
        subtitle.maximumNumberOfLines = 2
        subtitle.preferredMaxLayoutWidth = textWidth
        let subHeight = min(ceil(subtitle.fittingSize.height), 40)
        let block = 24 + 7 + subHeight
        let top = 44 + (100 - block) / 2
        title.frame = NSRect(x: textX, y: top, width: textWidth, height: 24)
        subtitle.frame = NSRect(x: textX, y: top + 31, width: textWidth, height: subHeight)
        addSubview(title)
        addSubview(subtitle)

        // Footer: divider at height-64, buttons 118×36 on the right.
        let footerTop = height - 64
        let progress = u["progress"] != nil || u["progressText"] != nil
        let panelTop: CGFloat = 44 + 100 + 20
        let panelBottom = footerTop - 36 - (progress ? 30 : 0)
        notesPanel.frame = NSRect(x: 40, y: panelTop, width: width - 80, height: panelBottom - panelTop)
        if notesPanel.superview == nil { addSubview(notesPanel) }
        notesScroll.frame = notesPanel.bounds
        if notesScroll.superview == nil { notesPanel.addSubview(notesScroll) }
        let notes = u["notes"] as? [[String: Any]] ?? []
        if shownNotes.map({ NSArray(array: $0).isEqual(to: notes) }) != true {
            shownNotes = notes
            notesText.textStorage?.setAttributedString(MdUpdateSheetView.notesText(notes))
            notesText.frame.size.width = notesScroll.contentSize.width
            notesText.scroll(.zero)
        }

        if progress {
            let bar = NSProgressIndicator(frame: NSRect(x: 40, y: panelBottom + 18, width: 0, height: 12))
            bar.style = .bar
            bar.controlSize = .small
            if let value = (u["progress"] as? NSNumber)?.doubleValue {
                bar.isIndeterminate = false
                bar.minValue = 0
                bar.maxValue = 1
                bar.doubleValue = value
            } else {
                bar.isIndeterminate = true
                bar.startAnimation(nil)
            }
            let label = MdShellStyle.label(u["progressText"] as? String ?? "", .monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                                           MdUpdateSheetView.note)
            let labelWidth = ceil(label.fittingSize.width) + 2
            label.frame = NSRect(x: width - 40 - labelWidth, y: panelBottom + 16, width: labelWidth, height: 16)
            bar.frame.size.width = max(40, label.frame.minX - 12 - 40)
            addSubview(bar)
            addSubview(label)
        }

        let divider = MdPaletteView(frame: NSRect(x: 0, y: footerTop, width: width, height: 1))
        divider.wantsLayer = true
        divider.paletteBackground = MdPalette.color(0xEDEEF0, 0xFFFFFF, darkAlpha: 0.08)
        addSubview(divider)

        var right = width - 20
        for spec in specs.reversed() {
            let button = MdUpdateButton(spec["label"] as? String ?? "", primary: spec["primary"] as? Bool == true)
            button.isEnabled = spec["enabled"] as? Bool ?? true
            button.target = self
            button.action = #selector(clicked(_:))
            if spec["primary"] as? Bool == true { button.keyEquivalent = "\r" }
            if spec["cancel"] as? Bool == true { button.keyEquivalent = "\u{1b}" }
            buttonIds[ObjectIdentifier(button)] = spec["id"] as? String ?? ""
            let buttonWidth = max(118, ceil(button.intrinsicContentSize.width))
            right -= buttonWidth
            button.frame = NSRect(x: right, y: footerTop + 14, width: buttonWidth, height: 36)
            right -= 8
            addSubview(button)
        }

        if let note = u["note"] as? String, !note.isEmpty {
            var x: CGFloat = 20
            if u["spinner"] as? Bool == true {
                let spinner = NSProgressIndicator(frame: NSRect(x: x, y: footerTop + 25, width: 14, height: 14))
                spinner.style = .spinning
                spinner.controlSize = .small
                spinner.startAnimation(nil)
                addSubview(spinner)
                x += 22
            }
            let color = u["noteTone"] as? String == "warn" ? MdPalette.rgb(0xF57C2C) : MdUpdateSheetView.note
            let label = MdShellStyle.label(note, .systemFont(ofSize: 12), color)
            label.lineBreakMode = .byTruncatingTail
            label.toolTip = note
            label.frame = NSRect(x: x, y: footerTop + 24, width: max(0, right - x - 8), height: 16)
            addSubview(label)
        }
    }

    private lazy var notesPanel: MdPaletteView = {
        let panel = MdPaletteView()
        panel.wantsLayer = true
        panel.layer?.cornerRadius = 8
        panel.layer?.masksToBounds = true
        // UU macOS color-home-update-confirm-log-bg: #C1CEE8 at 10%.
        panel.paletteBackground = MdPalette.color(0xC1CEE8, 0xFFFFFF, alpha: 0.10, darkAlpha: 0.05)
        return panel
    }()

    @objc private func clicked(_ sender: NSButton) {
        guard let id = buttonIds[ObjectIdentifier(sender)] else { return }
        send?(id)
    }

    static let note = MdPalette.color(0x4E5969, 0xFFFFFF, darkAlpha: 0.66)
    static let markdownLinks = try? NSRegularExpression(
        pattern: #"\[([^\]\n]+)\]\((https?://(?:[^\s()]|\([^\s()]*\))+)\)"#, options: .caseInsensitive)

    /// Headings bold, "- " bullets with a hanging indent, **bold** and `code`.
    static func notesText(_ lines: [[String: Any]], bullet: String = "- ",
                          protectLinkDestinations: Bool = false) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let body = NSFont.systemFont(ofSize: 13)
        let bold = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let code = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let bulletWidth = (bullet as NSString).size(withAttributes: [.font: body]).width
        for (index, line) in lines.enumerated() {
            let kind = line["k"] as? String ?? "p"
            let paragraph = NSMutableParagraphStyle()
            paragraph.minimumLineHeight = 21
            paragraph.maximumLineHeight = 21
            if kind == "gap" {
                paragraph.minimumLineHeight = 6
                paragraph.maximumLineHeight = 6
                out.append(NSAttributedString(string: "\n", attributes: [.font: body, .paragraphStyle: paragraph]))
                continue
            }
            var text = line["t"] as? String ?? ""
            let indent = CGFloat(line["i"] as? Int ?? 0) * 14
            paragraph.firstLineHeadIndent = indent
            paragraph.headIndent = indent
            if kind == "b" {
                text = bullet + text
                paragraph.headIndent = indent + bulletWidth
            }
            if kind == "h", index > 0 { paragraph.paragraphSpacingBefore = 4 }
            let base: [NSAttributedString.Key: Any] = [
                .font: kind == "h" ? bold : body,
                .foregroundColor: kind == "h" ? MdPalette.text : note,
                .paragraphStyle: paragraph,
            ]
            let part = NSMutableAttributedString()
            let pattern = try? NSRegularExpression(pattern: "\\*\\*(.+?)\\*\\*|`([^`]+)`")
            let ns = text as NSString
            let inline = protectLinkDestinations ? maskLinkDestinationBold(in: text) : text
            var cursor = 0
            for match in pattern?.matches(in: inline, range: NSRange(location: 0, length: ns.length)) ?? [] {
                if match.range.location > cursor {
                    part.append(NSAttributedString(string: ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)),
                                                   attributes: base))
                }
                var attrs = base
                let inner: NSRange
                if match.range(at: 1).location != NSNotFound {
                    attrs[.font] = bold
                    inner = match.range(at: 1)
                } else {
                    attrs[.font] = code
                    attrs[.backgroundColor] = MdPalette.color(0x000000, 0xFFFFFF, alpha: 0.05, darkAlpha: 0.08)
                    inner = match.range(at: 2)
                }
                part.append(NSAttributedString(string: ns.substring(with: inner), attributes: attrs))
                cursor = match.range.location + match.range.length
            }
            if cursor < ns.length {
                part.append(NSAttributedString(string: ns.substring(from: cursor), attributes: base))
            }
            if index < lines.count - 1 { part.append(NSAttributedString(string: "\n", attributes: base)) }
            out.append(part)
        }
        return out
    }

    private static func maskLinkDestinationBold(in text: String) -> String {
        guard text.contains("**"), let links = markdownLinks else { return text }
        let masked = NSMutableString(string: text)
        for match in links.matches(in: text, range: NSRange(location: 0, length: masked.length)) {
            let range = match.range(at: 2)
            let destination = masked.substring(with: range)
            guard destination.contains("**"), URL(string: destination)?.host != nil else { continue }
            // The formatter reads characters from the original text at the same UTF-16 offsets.
            masked.replaceCharacters(in: range, with: destination.replacingOccurrences(of: "**", with: "__"))
        }
        return masked as String
    }
}

/// Header wash: pale blue → lavender left to right, fading into the surface
/// over the top 36%.
private final class MdUpdateWash: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        MdPalette.surface.setFill()
        bounds.fill()
        let dark: Bool
        if #available(macOS 10.14, *) {
            dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        } else {
            dark = false
        }
        let alpha: CGFloat = dark ? 0.10 : 1
        let band = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height * 0.36)
        NSGradient(colors: [MdPalette.rgb(0xDDEFFF, alpha), MdPalette.rgb(0xEEF3FF, alpha), MdPalette.rgb(0xEEE6FF, alpha)])?
            .draw(in: band, angle: 0)
        let surface = MdPalette.surface.usingColorSpace(.sRGB) ?? .white
        NSGradient(starting: surface.withAlphaComponent(0), ending: surface)?.draw(in: band, angle: 90)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// The blue rocket of the Flutter dialog, drawn with Core Graphics.
private final class MdRocketView: NSView {
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        let w = bounds.width, h = bounds.height, cx = w / 2
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor { MdPalette.rgb(hex, a).cgColor }
        func gradient(_ colors: [CGColor], _ stops: [CGFloat]) -> CGGradient {
            CGGradient(colorsSpace: space, colors: colors as CFArray, locations: stops)!
        }

        // Flame: a fading glow under the rocket.
        let flame = CGRect(x: cx - 9, y: h * 0.80 - 17, width: 18, height: 34)
        cg.saveGState()
        cg.addEllipse(in: flame)
        cg.clip()
        cg.drawLinearGradient(gradient([color(0x8FC3FF, 0.8), color(0x8FC3FF, 0)], [0, 1]),
                              start: CGPoint(x: cx, y: flame.minY), end: CGPoint(x: cx, y: flame.maxY), options: [])
        cg.restoreGState()

        // Fins.
        cg.setFillColor(color(0x3A7BFC))
        for s: CGFloat in [-1, 1] {
            let fin = CGMutablePath()
            fin.move(to: CGPoint(x: cx + s * 8, y: h * 0.42))
            fin.addQuadCurve(to: CGPoint(x: cx + s * 20, y: h * 0.70), control: CGPoint(x: cx + s * 22, y: h * 0.52))
            fin.addLine(to: CGPoint(x: cx + s * 9, y: h * 0.62))
            fin.closeSubpath()
            cg.addPath(fin)
            cg.fillPath()
        }

        // Body.
        let body = CGMutablePath()
        body.move(to: CGPoint(x: cx, y: h * 0.04))
        body.addCurve(to: CGPoint(x: cx + 10, y: h * 0.66),
                      control1: CGPoint(x: cx + 17, y: h * 0.16), control2: CGPoint(x: cx + 15, y: h * 0.48))
        body.addLine(to: CGPoint(x: cx - 10, y: h * 0.66))
        body.addCurve(to: CGPoint(x: cx, y: h * 0.04),
                      control1: CGPoint(x: cx - 15, y: h * 0.48), control2: CGPoint(x: cx - 17, y: h * 0.16))
        body.closeSubpath()
        let box = body.boundingBox
        cg.saveGState()
        cg.addPath(body)
        cg.clip()
        cg.drawLinearGradient(gradient([color(0x7DB8FF), color(0x3B86F7), color(0x2367E6)], [0, 0.45, 1]),
                              start: CGPoint(x: box.minX, y: box.midY), end: CGPoint(x: box.maxX, y: box.midY), options: [])
        cg.restoreGState()

        // Nozzle stripe.
        cg.setFillColor(color(0x1F5FD6))
        cg.addPath(CGPath(roundedRect: CGRect(x: cx - 1.6, y: h * 0.64 - 8, width: 3.2, height: 16),
                          cornerWidth: 1.6, cornerHeight: 2, transform: nil))
        cg.fillPath()

        // Window.
        let window = CGPoint(x: cx, y: h * 0.30)
        func circle(_ c: CGPoint, _ r: CGFloat, _ fill: CGColor) {
            cg.setFillColor(fill)
            cg.fillEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        }
        circle(window, 6.6, color(0xFFFFFF))
        circle(window, 4.0, color(0x3A7BFC))
        circle(CGPoint(x: window.x - 1.2, y: window.y - 1.2), 1.2, color(0xFFFFFF, 0.7))

        // Sparkles.
        cg.setFillColor(color(0x9CC7FF))
        for (c, r) in [(CGPoint(x: cx - 25, y: h * 0.36), CGFloat(3.2)), (CGPoint(x: cx + 25, y: h * 0.27), CGFloat(2.6))] {
            let star = CGMutablePath()
            star.move(to: CGPoint(x: c.x, y: c.y - r))
            star.addQuadCurve(to: CGPoint(x: c.x + r, y: c.y), control: c)
            star.addQuadCurve(to: CGPoint(x: c.x, y: c.y + r), control: c)
            star.addQuadCurve(to: CGPoint(x: c.x - r, y: c.y), control: c)
            star.addQuadCurve(to: CGPoint(x: c.x, y: c.y - r), control: c)
            star.closeSubpath()
            cg.addPath(star)
            cg.fillPath()
        }
    }
}

/// UU's update buttons: 118×36, radius 4, 14 pt. Primary: Brand1 #3A7BFC
/// (hover #275BD6, disabled #8CB8FF); others: black 6% (hover 10%).
private final class MdUpdateButton: NSButton {
    private let primary: Bool
    private var hover = false { didSet { refresh() } }
    private var tracking: NSTrackingArea?

    init(_ label: String, primary: Bool) {
        self.primary = primary
        super.init(frame: .zero)
        title = label
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 4
        focusRingType = .none
        setButtonType(.momentaryChange)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize {
        let size = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 14)])
        return NSSize(width: ceil(size.width) + 20, height: 36)
    }

    override var isEnabled: Bool { didSet { refresh() } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }
    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    private func refresh() {
        let background: NSColor
        let foreground: NSColor
        if primary {
            background = !isEnabled ? MdPalette.rgb(0x8CB8FF) : hover ? MdPalette.rgb(0x275BD6) : MdPalette.rgb(0x3A7BFC)
            foreground = .white
        } else {
            background = MdPalette.color(0x000000, 0xFFFFFF, alpha: hover && isEnabled ? 0.10 : 0.06,
                                         darkAlpha: hover && isEnabled ? 0.14 : 0.08)
            foreground = isEnabled ? MdPalette.text : MdPalette.muted
        }
        var resolved = background.cgColor
        if #available(macOS 11.0, *) {
            effectiveAppearance.performAsCurrentDrawingAppearance { resolved = background.cgColor }
        }
        layer?.backgroundColor = resolved
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 14), .foregroundColor: foreground, .paragraphStyle: paragraph,
        ])
    }
}

// MARK: - Click reliability

/// Native views are rebuilt from Flutter's state. A rebuild between mouse down
/// and mouse up replaces the control being clicked, so the click is lost (the
/// "press twice" feel). While the left button is held in this app, the latest
/// render per owner waits and runs once the button is released.
enum MdPressGuard {
    private static var pending: [ObjectIdentifier: () -> Void] = [:]
    private static var timer: Timer?

    /// Logs native rebuilds slower than 40 ms (they delay clicks).
    static func logSlow(_ what: String, since start: CFTimeInterval) {
        let ms = (CACurrentMediaTime() - start) * 1000
        if ms > 40 { NSLog("MyDesk slow render: %@ %.0f ms", what, ms) }
    }

    static func hold(_ owner: AnyObject, _ render: @escaping () -> Void) -> Bool {
        let key = ObjectIdentifier(owner)
        guard NSApp.isActive, NSEvent.pressedMouseButtons & 1 != 0 else {
            pending[key] = nil
            return false
        }
        pending[key] = render
        if timer == nil {
            let t = Timer(timeInterval: 0.02, repeats: true) { t in
                guard NSEvent.pressedMouseButtons & 1 == 0 || !NSApp.isActive else { return }
                t.invalidate()
                timer = nil
                let renders = Array(pending.values)
                pending = [:]
                // After the click's own action has been dispatched.
                DispatchQueue.main.async { renders.forEach { $0() } }
            }
            // .common: also fires while a control tracks the mouse.
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
        return true
    }
}

/// Device cards act on a single click at once; a second click that the
/// system counts as a double click (wherever it lands after the page
/// changed) runs the double-click action instead and is swallowed.
enum MdDoubleClickFollow {
    private static var armed: (window: NSWindow, point: NSPoint, until: TimeInterval, action: () -> Void)?
    private static var monitor: Any?

    static func arm(_ action: @escaping () -> Void) {
        guard let event = NSApp.currentEvent, let window = event.window else { return }
        armed = (window, event.locationInWindow, event.timestamp + NSEvent.doubleClickInterval, action)
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { event in
                guard let a = armed else { return event }
                if event.timestamp > a.until || event.window !== a.window { armed = nil; return event }
                let d = hypot(event.locationInWindow.x - a.point.x, event.locationInWindow.y - a.point.y)
                guard event.clickCount == 2, d <= 6 else { armed = nil; return event }
                armed = nil
                a.action()
                return nil
            }
        }
    }
}
