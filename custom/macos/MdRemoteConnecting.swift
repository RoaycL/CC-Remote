import AppKit
import FlutterMacOS
import SwiftUI

@available(macOS 11, *)
final class MdRemoteConnectingFactory: NSObject, FlutterPlatformViewFactory {
    static let viewType = "mydesk/remote_connecting"
    private let messenger: FlutterBinaryMessenger

    init(messenger: FlutterBinaryMessenger) {
        self.messenger = messenger
    }

    func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
        FlutterStandardMessageCodec.sharedInstance()
    }

    func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
        let args = args as? [String: String] ?? [:]
        let channel = FlutterMethodChannel(name: "\(Self.viewType)/\(viewId)", binaryMessenger: messenger)
        return NSHostingView(rootView: MdRemoteConnectingView(
            title: args["title"] ?? "",
            message: args["message"] ?? "",
            cancelLabel: args["cancel"] ?? ""
        ) {
            channel.invokeMethod("cancel", arguments: nil)
        })
    }
}

@available(macOS 11, *)
private struct MdRemoteConnectingView: View {
    let title: String
    let message: String
    let cancelLabel: String
    let cancel: () -> Void

    var body: some View {
        let surface = RoundedRectangle(cornerRadius: 12)
        let ink = Color(MdPalette.color(0x1C2320, 0xE9EDEA))

        VStack(spacing: 18) {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(red: 43 / 255, green: 95 / 255, blue: 138 / 255))
                .frame(width: 160, height: 100)
                .shadow(color: Color(red: 20 / 255, green: 30 / 255, blue: 25 / 255).opacity(0.2),
                        radius: 12, x: 0, y: 8)
                .accessibilityHidden(true)

            Text(verbatim: title)
                .font(.system(size: 20, weight: .bold))
                .accessibilityAddTraits(.isHeader)

            Text(verbatim: message)
                .font(.system(size: 14))
                .foregroundColor(Color(MdPalette.color(0x5C6660, 0xA7B0AB)))

            Button(action: cancel) {
                Text(verbatim: cancelLabel)
                    .font(.system(size: 14))
                    .padding(.horizontal, 18)
                    .frame(height: 36)
                    .background(Capsule().fill(Color(MdPalette.color(0xE6E8E3, 0x2A302D))))
                    .contentShape(Capsule())
            }
            .buttonStyle(PlainButtonStyle())
            .keyboardShortcut(.cancelAction)
        }
        .multilineTextAlignment(.center)
        .foregroundColor(ink)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surface.fill(Color(MdPalette.color(0xF3F4F1, 0x141816))))
        .overlay(surface.strokeBorder(Color(MdPalette.color(0xDADDD7, 0x343B37)))
            .allowsHitTesting(false))
    }
}
