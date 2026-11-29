import XCTest
@testable import Syrus

@MainActor
final class LiveActivityTests: XCTestCase {
    func testBridgeAcceptsOnlyExplicitStartMessagesWithNumericJobID() {
        let bridge = LiveActivityBridge()
        var received: Int?
        bridge.onStart = { received = $0 }
        bridge.receive(["action": "start", "job_id": 42])
        XCTAssertEqual(received, 42)
    }
}
