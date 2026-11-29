import Foundation
import WebKit

final class LiveActivityBridge: NSObject, WKScriptMessageHandler {
    var onStart: ((Int) -> Void)?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        receive(message.body)
    }

    func receive(_ messageBody: Any) {
        guard let body = messageBody as? [String: Any],
              body["action"] as? String == "start",
              let jobID = (body["job_id"] as? NSNumber)?.intValue else { return }
        onStart?(jobID)
    }
}
