import Cocoa
import LocalAuthentication

@available(macOS 11, *)
final class MdRemoteAutoUnlockPrompt {
    typealias Reply = (Any?) -> Void

    private struct Request {
        weak var window: NSWindow?
        let id: String
        let args: [String: Any]
        let reply: Reply
    }

    private var pending: [String: Request] = [:]

    func enqueue(_ args: [String: Any], in window: NSWindow, reply: @escaping Reply) -> Bool {
        guard let state = args["sessionCard"] as? [String: Any],
              state["layout"] as? String == "locked", state["touchId"] is String,
              let sessionID = state["sessionID"] as? String, let id = args["id"] as? String
        else { return false }

        guard pending[sessionID] == nil else { reply(["button": -1]); return true }
        pending[sessionID] = Request(window: window, id: id, args: args, reply: reply)
        return true
    }

    func present(for selected: String, in window: NSWindow,
                 show: ([String: Any], @escaping Reply) -> Void) {
        guard window.isKeyWindow, window.isVisible, !window.isMiniaturized,
              window.attachedSheet == nil,
              let request = pending[selected], request.window === window else { return }
        var error: NSError?
        if LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            show(request.args) { [weak self] reply in
                guard let self = self, self.pending[selected]?.id == request.id else { return }
                // Switching tabs dismisses the view. The request still belongs to that tab.
                guard (reply as? [String: Any])?["button"] as? Int != -1 else { return }
                self.pending[selected] = nil
                request.reply(reply)
            }
        } else {
            pending[selected] = nil
            // The Dart owner still has to authenticate with the Mac's login password.
            request.reply(["button": 2])
        }
    }

    func dismiss(ids: [String]?) {
        let sessions = pending.keys.filter { sessionID in
            guard let request = pending[sessionID] else { return false }
            return ids?.contains(request.id) != false
        }
        for sessionID in sessions {
            pending.removeValue(forKey: sessionID)?.reply(["button": -1])
        }
    }
}
