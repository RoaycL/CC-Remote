import SwiftUI
import Combine

@available(macOS 11, *)
extension MdShellController {
    fileprivate func hitSwiftOverlay(_ point: NSPoint) -> NSView? {
        guard !blocked else { return nil }
        if let overlay = remoteSetupOverlay, overlay.frame.contains(point) {
            return overlay.hitTest(point) ?? overlay
        }
        return swiftIncomingOverlay?.hitTest(point)
    }

    fileprivate func updateOverlayAccessibility() {
        let hidden = remoteSetupOverlay != nil || (incomingExpanded && swiftIncomingOverlay != nil && !blocked)
        ([pageHost, sidebar, bar, barLine] as [NSView]).forEach { $0.setAccessibilityHidden(hidden) }
        deviceHeader?.setAccessibilityHidden(hidden)
        swiftIncomingOverlay?.setAccessibilityHidden(blocked || remoteSetupOverlay != nil)
    }

    fileprivate func updateSwiftIncoming(_ banner: [String: Any]?, details: [String: Any]?,
                                         opening: Bool, modalChanged: Bool) {
        let overlay = (swiftIncomingOverlay as? MdSwiftIncomingOverlay)
            ?? MdSwiftIncomingOverlay(frame: view.bounds) { [weak self] state, id, value in
                guard let self = self, self.canActOnPresentation, self.remoteSetupOverlay == nil else { return }
                self.sendPresentation(.incoming, from: state, id, value)
            }
        swiftIncomingOverlay = overlay
        if overlay.superview == nil || modalChanged {
            view.addSubview(overlay, positioned: blocked ? .below : .above, relativeTo: flutter.view)
        }
        overlay.interactive = !blocked
        overlay.update(banner: banner, details: details)
        if opening && !blocked, let window = view.window, !window.makeFirstResponder(overlay.subviews.first) {
            window.makeFirstResponder(nil)
        }
        updateOverlayAccessibility()
    }

    fileprivate func hideSwiftIncoming() {
        swiftIncomingOverlay?.removeFromSuperview()
        swiftIncomingOverlay = nil
        updateOverlayAccessibility()
    }
}

@available(macOS 11, *)
private final class MdSwiftIncomingOverlay: NSView {
    private static let bannerY: CGFloat = 14
    private static let bannerHeight: CGFloat = 38
    private let model = MdSwiftIncomingModel()
    var interactive = true

    var coreRevision: Int? { model.details?["nativeCoreInputRevision"] as? Int }
    private var expanded: Bool { model.details != nil }
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    init(frame: NSRect, send: @escaping ([String: Any], String, Int?) -> Void) {
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        let host = NSHostingView(rootView: MdSwiftIncomingView(model: model, send: send))
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    static func bannerWidth(_ width: CGFloat) -> CGFloat { min(343, max(0, width - 24)) }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard interactive, !isHidden else { return nil }
        let local = convert(point, from: superview)
        let width = Self.bannerWidth(bounds.width)
        let banner = NSRect(x: bounds.midX - width / 2, y: Self.bannerY,
                            width: width, height: Self.bannerHeight)
        guard expanded ? bounds.contains(local) : banner.contains(local) else { return nil }
        return super.hitTest(point) ?? self
    }

    func update(banner: [String: Any]?, details: [String: Any]?) {
        if let banner = banner, !NSDictionary(dictionary: model.banner ?? [:]).isEqual(to: banner) {
            model.banner = banner
        }
        if !NSDictionary(dictionary: model.details ?? [:]).isEqual(to: details ?? [:]) {
            model.details = details
            model.durations = [:]
        }
    }

    func updateTimers(_ durations: [String: String]) {
        if expanded { model.durations = durations }
    }
}

@available(macOS 11, *)
private final class MdSwiftIncomingModel: ObservableObject {
    @Published var banner: [String: Any]?
    @Published var details: [String: Any]?
    @Published var durations: [String: String] = [:]
}

@available(macOS 11, *)
private struct MdSwiftIncomingView: View {
    @ObservedObject var model: MdSwiftIncomingModel
    let send: ([String: Any], String, Int?) -> Void

    var body: some View {
        GeometryReader { viewport in
            VStack(spacing: 18) {
                banner(width: MdSwiftIncomingOverlay.bannerWidth(viewport.size.width))
                if let details = model.details {
                    detailCard(details, available: viewport.size.height - 84)
                        .frame(maxWidth: min(420, max(0, viewport.size.width - 24)))
                }
            }
            .padding(.top, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .ignoresSafeArea()
    }

    private func banner(width: CGFloat) -> some View {
        let banner = model.banner ?? [:]
        let details = model.details
        let title = banner["title"] as? String ?? ""
        let subtitle = (details?["subtitle"] ?? banner["subtitle"]) as? String ?? ""
        let button = (details?["collapse"] ?? banner["tooltip"]) as? String ?? ""
        return Button {
            if let details = details { send(details, "collapse", nil) }
            else { send(banner, "banner", nil) }
        } label: {
            HStack(spacing: 10) {
                Circle().fill(Color(MdPalette.rgb(0xF2B544))).frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(verbatim: title.isEmpty ? subtitle : "\(title) · \(subtitle)")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1).minimumScaleFactor(0.8)
                Text(verbatim: button).font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10).frame(height: 22)
                    .background(Capsule().fill(Color(MdPalette.rgb(0x3A433F))))
                    .fixedSize()
            }
            .padding(.horizontal, 12)
            .foregroundColor(.white)
            .frame(width: width, height: 38)
            .background(Capsule().fill(Color(MdPalette.rgb(0x1C2320))))
            .contentShape(Capsule())
        }
        .buttonStyle(PlainButtonStyle())
        .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
    }

    private func detailCard(_ details: [String: Any], available: CGFloat) -> some View {
        let busy = details["busy"] as? Bool == true
        let rows = details["sessions"] as? [[String: Any]] ?? []
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Circle().fill(Color(MdPalette.rgb(0xA86A12))).frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(verbatim: details["subtitle"] as? String ?? "")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Color(MdDeviceGridStyle.ink))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button(details["collapse"] as? String ?? "") { send(details, "collapse", nil) }
                    .buttonStyle(PlainButtonStyle())
                    .foregroundColor(Color(MdDeviceGridStyle.muted))
                    .font(.system(size: 12))
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16).frame(minHeight: 41)
            if let notice = details["notice"] as? String, !notice.isEmpty {
                Text(verbatim: notice).font(.system(size: 12))
                    .foregroundColor(Color(MdDeviceGridStyle.muted))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 6)
            }
            if !rows.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(rows.indices, id: \.self) { index in
                            if index > 0 { Divider() }
                            session(rows[index], busy: busy, details: details)
                        }
                    }
                }
                .frame(height: min(CGFloat(rows.count * 61 - 1), max(60, min(305, available - 116))))
            }
            if let all = details["disconnectAll"] as? String, !all.isEmpty {
                Button(all) { send(details, "disconnectAll", nil) }
                    .buttonStyle(MdRemoteDialogButtonStyle(role: .danger, fullWidth: true))
                    .disabled(busy)
                    .padding(.horizontal, 16).padding(.vertical, 14)
            }
        }
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(MdDeviceGridStyle.surface)))
        .shadow(color: .black.opacity(0.22), radius: 22, y: 8)
    }

    private func session(_ row: [String: Any], busy: Bool, details: [String: Any]) -> some View {
        let id = row["id"] as? Int
        let kind = row["kind"] as? String ?? ""
        let duration = id.flatMap { model.durations[String($0)] } ?? row["duration"] as? String ?? ""
        return HStack(spacing: 12) {
            Image(systemName: row["symbol"] as? String ?? "desktopcomputer")
                .font(.system(size: 14)).foregroundColor(.white)
                .frame(width: 40, height: 28)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(MdPalette.rgb(0x3C6E5A))))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: row["title"] as? String ?? "")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Color(MdDeviceGridStyle.ink)).lineLimit(1)
                Text(verbatim: [kind, duration].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundColor(Color(MdDeviceGridStyle.muted))
            }
            Spacer(minLength: 0)
            if let id = id, let disconnect = row["disconnect"] as? String, !disconnect.isEmpty {
                Button(disconnect) { send(details, "disconnect", id) }
                    .buttonStyle(MdRemoteDialogButtonStyle(role: .dangerQuiet))
                    .disabled(busy)
            } else if let trailing = row["trailing"] as? String, !trailing.isEmpty {
                Text(verbatim: trailing).font(.system(size: 12))
                    .foregroundColor(Color(MdDeviceGridStyle.muted))
            }
        }
        .padding(.horizontal, 16).frame(minHeight: 60)
    }
}
