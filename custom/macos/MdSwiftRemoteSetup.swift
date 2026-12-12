import SwiftUI

@available(macOS 11, *)
extension MdShellController {
    fileprivate func showRemoteSetup(from source: MdSwiftPage) {
        guard page === source, canNavigateNativeCore,
              MdSwiftRemoteSetupOverlay.hasActions(source.state.values) else { return }
        let overlay = MdSwiftRemoteSetupOverlay(frame: view.bounds, source: source, action: {
            [weak self, weak source] revision, kind, index in
            guard let self = self, let source = source, self.page === source, self.remoteSetupOverlay != nil,
                  self.canUseNativePage(setup: true),
                  source.state.values["nativeCoreAssistRevision"] as? Int == revision,
                  let rows = source.state.values["remoteSetup"] as? [[String: Any]],
                  rows.contains(where: { $0["kind"] as? String == kind && $0["index"] as? Int == index }) else { return }
            if kind == "account" { self.closeRemoteSetup() }
            let value: Any = revision == nil ? kind : index
            source.sendAssist("setup", value, revision: revision)
        }, close: { [weak self] in self?.closeRemoteSetup() })
        remoteSetupOverlay = overlay
        view.addSubview(overlay)
        if view.window?.makeFirstResponder(overlay.subviews.first) == false { view.window?.makeFirstResponder(nil) }
        updateOverlayAccessibility()
    }

    fileprivate func validateRemoteSetup() {
        guard let overlay = remoteSetupOverlay as? MdSwiftRemoteSetupOverlay,
              let source = overlay.source, source === page, source.window != nil,
              canUseNativePage(setup: true),
              let rows = source.state.values["remoteSetup"] as? [[String: Any]], !rows.isEmpty else {
            closeRemoteSetup()
            return
        }
    }

    private func closeRemoteSetup() {
        remoteSetupOverlay?.removeFromSuperview()
        remoteSetupOverlay = nil
        updateOverlayAccessibility()
    }
}

@available(macOS 11, *)
private final class MdSwiftRemoteSetupOverlay: NSView {
    private(set) weak var source: MdSwiftPage?

    static func hasActions(_ state: [String: Any]) -> Bool {
        (state["remoteSetup"] as? [[String: Any]])?.contains { $0["index"] is Int } == true
    }

    static func title(_ language: MdDeviceGridLanguage) -> String {
        language.text("让这台电脑可以被远程", "讓這臺電腦可以被遠端", "Let others connect to this Mac")
    }

    init(frame: NSRect, source: MdSwiftPage, action: @escaping (Int?, String, Int) -> Void,
         close: @escaping () -> Void) {
        self.source = source
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        let host = NSHostingView(rootView: MdSwiftRemoteSetupCard(page: source.state, action: action, close: close))
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var mouseDownCanMoveWindow: Bool { false }
}

@available(macOS 11, *)
private struct MdSwiftRemoteSetupCard: View {
    @ObservedObject var page: MdSwiftPageState
    let action: (Int?, String, Int) -> Void
    let close: () -> Void

    private var language: MdDeviceGridLanguage {
        MdDeviceGridLanguage(page.values["deviceGridTitle"] as? String ?? "")
    }

    var body: some View {
        let rows = page.values["remoteSetup"] as? [[String: Any]] ?? []
        let remaining = rows.filter { $0["index"] is Int }.count
        let revision = page.values["nativeCoreAssistRevision"] as? Int
        GeometryReader { viewport in
            ZStack {
                Color(MdPalette.rgb(0x1C2320, 0.32)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 14) {
                    heading(remaining: remaining)
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(rows.indices, id: \.self) { index in
                                if index > 0 { Divider() }
                                row(rows[index], revision: revision)
                            }
                        }
                    }
                    .frame(height: min(CGFloat(rows.count * 63), max(62, viewport.size.height - 168)))
                    HStack {
                        Spacer()
                        Button(remaining == 0 ? language.text("完成", "完成", "Done")
                               : language.text("稍后", "稍後", "Later"), action: close)
                            .buttonStyle(MdRemoteDialogButtonStyle())
                            .keyboardShortcut(.cancelAction)
                    }
                }
                .padding(24)
                .frame(maxWidth: 480)
                .background(RoundedRectangle(cornerRadius: 18).fill(Color(MdDeviceGridStyle.surface)))
                .shadow(color: .black.opacity(0.20), radius: 26, y: 12)
                .padding(12)
            }
        }
        .ignoresSafeArea()
    }

    private func heading(remaining: Int) -> some View {
        let detail = remaining == 0
            ? language.text("远程协助准备步骤已完成。", "遠端協助準備步驟已完成。",
                            "The remote assistance setup steps are complete.")
            : language.text("还差 \(remaining) 步。完成这些步骤可为远程协助做好准备。",
                            "還差 \(remaining) 步。完成這些步驟可為遠端協助做好準備。",
                            remaining == 1 ? "One setup step remaining for remote assistance."
                                           : "\(remaining) setup steps remaining for remote assistance.")
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: MdSwiftRemoteSetupOverlay.title(language))
                .font(.system(size: 18, weight: .bold))
                .foregroundColor(Color(MdDeviceGridStyle.ink))
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: detail).font(.system(size: 13))
                .foregroundColor(Color(MdDeviceGridStyle.muted))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minHeight: 48, alignment: .topLeading)
    }

    private func row(_ row: [String: Any], revision: Int?) -> some View {
        let kind = row["kind"] as? String ?? ""
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: row["title"] as? String ?? "")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Color(MdDeviceGridStyle.ink))
                Text(verbatim: row["body"] as? String ?? "")
                    .font(.system(size: 12))
                    .foregroundColor(Color(MdDeviceGridStyle.muted))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if let index = row["index"] as? Int, let label = row["action"] as? String {
                Button(label) { action(revision, kind, index) }
                    .buttonStyle(MdRemoteDialogButtonStyle(role: kind == "account" ? .primary : .neutral))
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark").accessibilityHidden(true)
                    Text(verbatim: kind == "installService" ? language.text("已安装", "已安裝", "Installed")
                         : language.text("已开启", "已開啟", "Enabled"))
                }
                .font(.system(size: 13))
                .foregroundColor(Color(MdDeviceGridStyle.deepGreen))
                .fixedSize()
            }
        }
        .padding(.vertical, 8)
        .frame(minHeight: 62)
    }
}
