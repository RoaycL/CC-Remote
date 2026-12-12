import Cocoa
import Combine
import SwiftUI

struct MdTerminalLayout {
    static let margin: CGFloat = 28
    static let headerHeight: CGFloat = 64
    static let columnSpacing: CGFloat = 16

    let sidebarWidth: CGFloat
    let viewport: NSRect

    init(size: NSSize) {
        let columns = max(0, size.width - 2 * Self.margin - Self.columnSpacing)
        sidebarWidth = min(300, (columns * 0.4).rounded(.down))
        viewport = NSRect(x: Self.margin, y: Self.headerHeight,
                          width: columns - sidebarWidth,
                          height: max(0, size.height - Self.headerHeight - Self.margin))
    }
}

struct MdTerminalSnapshot {
    struct Command: Identifiable {
        let id: String
        let text: String
        let description: String

        init?(_ value: [String: String]) {
            guard let id = value["id"], let text = value["text"],
                  let description = value["description"] else { return nil }
            self.id = id
            self.text = text
            self.description = description
        }
    }

    let tabKey: String
    let title: String
    let statusLabel: String
    let isConnected: Bool
    let platform: String
    let canAct: Bool
    let canInsert: Bool
    let commands: [Command]
    private let labels: [String: String]

    init?(_ value: Any?) {
        guard let value = value as? [String: Any],
              let tabKey = value["tabKey"] as? String, let title = value["title"] as? String,
              let status = value["status"] as? String, let statusLabel = value["statusLabel"] as? String,
              let commands = value["commands"] as? [[String: String]],
              let labels = value["labels"] as? [String: String] else { return nil }
        let connected = status == "connected"
        self.tabKey = tabKey
        self.title = title
        self.statusLabel = statusLabel
        self.isConnected = connected
        self.platform = value["platform"] as? String ?? ""
        self.canAct = !tabKey.isEmpty && value["canAct"] as? Bool == true
        self.canInsert = !tabKey.isEmpty && connected && value["canInsert"] as? Bool == true
        self.commands = commands.compactMap(Command.init)
        self.labels = labels
    }

    func label(_ key: String, _ fallback: String) -> String { labels[key] ?? fallback }
}

enum MdTerminalAction: String {
    case clear, copyOutput, insertCommand
}

@available(macOS 11, *)
final class MdTerminalViewModel: ObservableObject {
    @Published var snapshot: MdTerminalSnapshot

    init(_ snapshot: MdTerminalSnapshot) { self.snapshot = snapshot }
}

@available(macOS 11, *)
struct MdSwiftTerminal: View {
    @ObservedObject var model: MdTerminalViewModel
    let close: () -> Void
    let send: (MdTerminalAction, String, String?) -> Void

    var body: some View {
        GeometryReader { geometry in
            let layout = MdTerminalLayout(size: geometry.size)
            let snapshot = model.snapshot
            VStack(spacing: 0) {
                header(snapshot).frame(height: MdTerminalLayout.headerHeight)
                HStack(spacing: MdTerminalLayout.columnSpacing) {
                    Color.clear
                        .frame(width: layout.viewport.width, height: layout.viewport.height)
                        .accessibilityHidden(true)
                    sidebar(snapshot)
                        .frame(width: layout.sidebarWidth, height: layout.viewport.height)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, MdTerminalLayout.margin)
        }
        .background(MdTerminalColor.canvas)
        .buttonStyle(PlainButtonStyle())
        .ignoresSafeArea()
    }

    private func header(_ snapshot: MdTerminalSnapshot) -> some View {
        let back = snapshot.label("back", "Back")
        return HStack(spacing: 14) {
            Button(action: close) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 36, height: 36)
                    .background(MdTerminalColor.button)
                    .cornerRadius(8)
            }
            .accessibilityLabel(Text(verbatim: back))
            .help(back)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: snapshot.title)
                    .font(.system(size: 20, weight: .bold))
                    .lineLimit(1)
                    .help(snapshot.title)
                HStack(spacing: 5) {
                    Circle()
                        .fill(snapshot.isConnected ? MdTerminalColor.connectedDot : MdTerminalColor.secondary)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(verbatim: snapshot.statusLabel).font(.system(size: 12))
                }
                .foregroundColor(snapshot.isConnected ? MdTerminalColor.accent : MdTerminalColor.secondary)
            }
            Spacer(minLength: 8)
            toolbarButton(snapshot.label("clear", "Clear screen"), enabled: snapshot.canAct) {
                send(.clear, snapshot.tabKey, nil)
            }
            toolbarButton(snapshot.label("copyOutput", "Copy output"), enabled: snapshot.canAct) {
                send(.copyOutput, snapshot.tabKey, nil)
            }
        }
        .foregroundColor(MdTerminalColor.text)
    }

    private func toolbarButton(_ label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: label)
                .font(.system(size: 14))
                .fixedSize()
                .padding(.horizontal, 14)
                .frame(height: 36)
                .background(MdTerminalColor.button)
                .cornerRadius(8)
        }
        .opacity(enabled ? 1 : 0.55)
        .disabled(!enabled)
    }

    private func sidebar(_ snapshot: MdTerminalSnapshot) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                if !snapshot.commands.isEmpty {
                    heading(snapshot.label("commonCommands", "Common commands"))
                    ForEach(snapshot.commands) { command in
                        commandButton(command, snapshot: snapshot)
                    }
                    Text(verbatim: snapshot.label("inputHint", "Click a command to insert it. Press Enter to run it."))
                        .font(.system(size: 12))
                        .foregroundColor(MdTerminalColor.secondary)
                        .padding(.top, 6)
                }
                if !snapshot.platform.isEmpty {
                    if !snapshot.commands.isEmpty {
                        Divider().overlay(MdTerminalColor.divider).padding(.vertical, 10)
                    }
                    heading(snapshot.label("peer", "Remote device"))
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: snapshot.label("platform", "System"))
                            .foregroundColor(MdTerminalColor.secondary)
                        Text(verbatim: snapshot.platform)
                            .foregroundColor(MdTerminalColor.text)
                    }
                    .font(.system(size: 13))
                }
            }
            .padding(19)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(MdTerminalColor.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(MdTerminalColor.border))
    }

    private func heading(_ label: String) -> some View {
        Text(verbatim: label)
            .font(.system(size: 16, weight: .bold))
            .foregroundColor(MdTerminalColor.text)
            .accessibilityAddTraits(.isHeader)
            .padding(.bottom, 6)
    }

    private func commandButton(_ command: MdTerminalSnapshot.Command, snapshot: MdTerminalSnapshot) -> some View {
        Button(action: { send(.insertCommand, snapshot.tabKey, command.id) }) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: command.text)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundColor(MdTerminalColor.text)
                Text(verbatim: command.description)
                    .font(.system(size: 12))
                    .foregroundColor(MdTerminalColor.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .opacity(snapshot.canInsert ? 1 : 0.55)
        .disabled(!snapshot.canInsert)
    }
}

@available(macOS 11, *)
private enum MdTerminalColor {
    static let canvas = Color(MdPalette.color(0xF3F4F1, 0x141816))
    static let surface = Color(MdPalette.color(0xFFFFFF, 0x1D2220))
    static let text = Color(MdPalette.color(0x1C2320, 0xE9EDEA))
    static let secondary = Color(MdPalette.color(0x5C6660, 0xA7B0AB))
    static let button = Color(MdPalette.color(0xE6E8E3, 0x2A302D))
    static let accent = Color(MdPalette.color(0x16825D, 0x4CC38A))
    static let connectedDot = Color(MdPalette.color(0x16825D, 0x2FA678))
    static let border = Color(MdPalette.color(0xE2E5E0, 0x2C3330))
    static let divider = Color(MdPalette.color(0x000000, 0x262C29, alpha: 0, darkAlpha: 1))
}
