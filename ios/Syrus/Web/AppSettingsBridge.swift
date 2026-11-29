import WebKit

/// Narrow web-to-native surface used only to present the iOS shell settings.
/// The handler accepts no payload and rejects subframes and foreign origins.
final class AppSettingsBridge: NSObject, WKScriptMessageHandler {
    static let messageName = "syrusAppSettings"

    private let server: () -> ServerURL?
    private let present: () -> Void

    init(server: @escaping () -> ServerURL?, present: @escaping () -> Void) {
        self.server = server
        self.present = present
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.messageName else { return }
        receive(url: message.frameInfo.request.url, isMainFrame: message.frameInfo.isMainFrame, body: message.body)
    }

    func receive(url: URL?, isMainFrame: Bool, body: Any) {
        guard let server = server(),
              Self.accepts(url: url, isMainFrame: isMainFrame, server: server),
              body is NSNull
        else { return }
        present()
    }

    static func accepts(url: URL?, isMainFrame: Bool, server: ServerURL) -> Bool {
        isMainFrame && url.map(server.sameOrigin(as:)) == true
    }
}
