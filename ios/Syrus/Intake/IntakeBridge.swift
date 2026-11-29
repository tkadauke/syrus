import Foundation
import WebKit

/// The only native/web intake surface. It exposes staged bytes, never web
/// credentials; the page performs uploads with its existing authenticated API.
@MainActor
final class IntakeBridge: NSObject, WKScriptMessageHandlerWithReply {
    static let handlerName = "syrusIntake"
    private let store: IntakeStore?
    private var serverOrigin: String?
    var capture: ((NativeCaptureRequest, @escaping (Result<Int, NativeCaptureError>) -> Void) -> Void)?
    weak var captureCoordinator: NativeCaptureCoordinator?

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
            if action == "capture", let sourceName = request["source"] as? String,
               let source = NativeCaptureSource(rawValue: sourceName), let capture {
                let chatPath = request["chatPath"] as? String
                guard chatPath?.range(of: #"^/chats/[0-9]+$"#, options: .regularExpression) != nil else {
                    return replyHandler(nil, "invalid_request")
                }
                capture(NativeCaptureRequest(source: source, serverOrigin: origin, chatPath: chatPath!)) { result in
                    switch result {
                    case .success(let count): replyHandler(["status": "selected", "count": count], nil)
                    case .failure(.cancelled): replyHandler(["status": "cancelled"], nil)
                    case .failure(let error): replyHandler(nil, error.rawValue)
                    }
                }
            } else if action == "list" {
                let payload: [[String: Any]] = try store.items(forServerOrigin: origin).map { item in
                    ["id": item.id.uuidString, "kind": item.kind.rawValue, "name": jsonValue(item.name), "mimeType": jsonValue(item.mimeType),
                     "size": item.byteSize, "value": jsonValue(item.value), "chatPath": jsonValue(item.chatPath)]
                }
                replyHandler(payload, nil)
            } else if action == "read", let rawID = request["id"] as? String, let id = UUID(uuidString: rawID), let data = try store.data(for: id, serverOrigin: origin) {
                replyHandler(data.base64EncodedString(), nil)
            } else if action == "readChunk", let rawID = request["id"] as? String, let id = UUID(uuidString: rawID),
                      let offset = request["offset"] as? Int, let length = request["length"] as? Int,
                      let data = try store.dataChunk(for: id, serverOrigin: origin, offset: offset, length: length) {
                replyHandler(data.base64EncodedString(), nil)
            } else if action == "stopScreencast" {
                captureCoordinator?.stopScreencast()
                replyHandler(true, nil)
            } else if action == "cancelScreencast" {
                captureCoordinator?.cancelScreencast()
                replyHandler(true, nil)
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
