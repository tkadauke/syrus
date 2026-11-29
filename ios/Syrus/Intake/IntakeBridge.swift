import Foundation
import WebKit

/// The only native/web intake surface. It exposes staged bytes, never web
/// credentials; the page performs uploads with its existing authenticated API.
@MainActor
final class IntakeBridge: NSObject, WKScriptMessageHandlerWithReply {
    static let handlerName = "syrusIntake"
    private let store: IntakeStore?
    private var serverOrigin: String?

    init(store: IntakeStore?) {
        self.store = store
    }

    func install(on controller: WKUserContentController) {
        controller.addScriptMessageHandler(self, contentWorld: .page, name: Self.handlerName)
    }

    func activate(server: ServerURL) {
        serverOrigin = server.url.originString
    }

    func notifyPage(_ webView: WKWebView) {
        guard let origin = serverOrigin, webView.url?.originString == origin else { return }
        webView.evaluateJavaScript("window.dispatchEvent(new CustomEvent('syrus:native-intake-ready'))")
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.frameInfo.isMainFrame, let origin = serverOrigin, message.frameInfo.request.url?.originString == origin,
              let request = message.body as? [String: Any], let action = request["action"] as? String, let store else {
            return replyHandler(nil, "unavailable")
        }
        do {
            if action == "list" {
                let payload: [[String: Any]] = try store.items(forServerOrigin: origin).map { item in
                    ["id": item.id.uuidString, "kind": item.kind.rawValue, "name": jsonValue(item.name), "mimeType": jsonValue(item.mimeType),
                     "size": item.byteSize, "value": jsonValue(item.value), "chatPath": jsonValue(item.chatPath)]
                }
                replyHandler(payload, nil)
            } else if action == "read", let rawID = request["id"] as? String, let id = UUID(uuidString: rawID), let data = try store.data(for: id, serverOrigin: origin) {
                replyHandler(data.base64EncodedString(), nil)
            } else if action == "acknowledge", let rawID = request["id"] as? String, let id = UUID(uuidString: rawID) {
                try store.acknowledge(id, serverOrigin: origin)
                replyHandler(true, nil)
            } else {
                replyHandler(nil, "invalid_request")
            }
        } catch {
            replyHandler(nil, "intake_error")
        }
    }

    private func jsonValue(_ value: String?) -> Any { value ?? NSNull() }
}
