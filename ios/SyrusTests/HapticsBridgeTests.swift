import WebKit
import XCTest
@testable import Syrus

private final class FeedbackSpy: HapticFeedbackProducing {
    var selections = 0
    var commits = 0
    func selection() { selections += 1 }
    func commit() { commits += 1 }
}

final class HapticQuantizerTests: XCTestCase {
    func testQuantizesDuplicatesSkippedBucketsAndDirectionReversal() {
        let feedback = FeedbackSpy()
        var time = 1.0
        let quantizer = HapticQuantizer(feedback: feedback, now: { time }, minimumInterval: 0.04, reduceMotion: { false })

        quantizer.begin(id: "drag_1", increment: 24)
        quantizer.move(id: "drag_1", distance: 23)
        quantizer.move(id: "drag_1", distance: 24)
        quantizer.move(id: "drag_1", distance: 24) // duplicate move
        time += 0.01
        quantizer.move(id: "drag_1", distance: 72) // consumed while throttled
        time += 0.05
        quantizer.move(id: "drag_1", distance: 72) // no delayed catch-up
        quantizer.move(id: "drag_1", distance: 47) // reversal crosses a bucket
        time += 0.05
        quantizer.move(id: "drag_1", distance: -24) // reversal across the origin

        XCTAssertEqual(feedback.selections, 3)
    }

    func testReducedMotionSuppressesSelectionsButNotCommitImpact() {
        let feedback = FeedbackSpy()
        let quantizer = HapticQuantizer(feedback: feedback, reduceMotion: { true })
        quantizer.begin(id: "drag", increment: 24)
        quantizer.move(id: "drag", distance: 48)
        quantizer.commit(id: "drag")
        XCTAssertEqual(feedback.selections, 0)
        XCTAssertEqual(feedback.commits, 1)
    }

    func testIgnoresStaleGestureMessages() {
        let feedback = FeedbackSpy()
        let quantizer = HapticQuantizer(feedback: feedback, reduceMotion: { false })
        quantizer.begin(id: "current", increment: 24)
        quantizer.move(id: "stale", distance: 48)
        quantizer.commit(id: "stale")
        XCTAssertEqual(feedback.selections, 0)
        XCTAssertEqual(feedback.commits, 0)
    }
}

@MainActor
final class HapticsBridgeValidationTests: XCTestCase {
    private func deliver(_ body: Any, to bridge: HapticsBridge) {
        let controller = WKUserContentController()
        let expectation = expectation(description: "script message")
        final class Handler: NSObject, WKScriptMessageHandler {
            let receive: (WKScriptMessage) -> Void
            init(receive: @escaping (WKScriptMessage) -> Void) { self.receive = receive }
            func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) { receive(message) }
        }
        let handler = Handler { message in
            bridge.userContentController(controller, didReceive: message)
            expectation.fulfill()
        }
        controller.add(handler, name: HapticsBridge.messageName)
        let webView = WKWebView(frame: .zero, configuration: { let config = WKWebViewConfiguration(); config.userContentController = controller; return config }())
        let data = try! JSONSerialization.data(withJSONObject: body)
        let json = String(data: data, encoding: .utf8)!
        webView.evaluateJavaScript("window.webkit.messageHandlers.\(HapticsBridge.messageName).postMessage(\(json))")
        wait(for: [expectation], timeout: 2)
        _ = handler
        _ = webView
    }

    func testAcceptsOnlyValidatedClosedMessages() {
        let feedback = FeedbackSpy()
        let quantizer = HapticQuantizer(feedback: feedback, minimumInterval: 0, reduceMotion: { false })
        let bridge = HapticsBridge(quantizer: quantizer)

        deliver(["type": "begin", "gestureId": "valid_1", "increment": 24], to: bridge)
        deliver(["type": "move", "gestureId": "valid_1", "distance": 24], to: bridge)
        deliver(["type": "move", "gestureId": "valid_1", "distance": 48, "extra": true], to: bridge)
        deliver(["type": "commit", "gestureId": "valid_1"], to: bridge)
        deliver(["type": "begin", "gestureId": "bad id", "increment": 24], to: bridge)
        deliver(["type": "begin", "gestureId": "valid_2", "increment": 2], to: bridge)
        deliver(["type": "move", "gestureId": "valid_2", "distance": 24], to: bridge)

        XCTAssertEqual(feedback.selections, 1)
        XCTAssertEqual(feedback.commits, 1)
    }
}
