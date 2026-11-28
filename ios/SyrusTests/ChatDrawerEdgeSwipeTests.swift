import XCTest
@testable import Syrus

final class ChatDrawerEdgeSwipeDecisionTests: XCTestCase {
    func testBeginsOnlyAtLeftEdgeForAnIntentionalHorizontalMotion() {
        XCTAssertTrue(ChatDrawerEdgeSwipeDecision.mayBegin(startX: 12, velocity: CGPoint(x: 400, y: 40), canNavigateBack: false))
        XCTAssertFalse(ChatDrawerEdgeSwipeDecision.mayBegin(startX: 25, velocity: CGPoint(x: 400, y: 40), canNavigateBack: false))
        XCTAssertFalse(ChatDrawerEdgeSwipeDecision.mayBegin(startX: 12, velocity: CGPoint(x: 100, y: 200), canNavigateBack: false))
        XCTAssertFalse(ChatDrawerEdgeSwipeDecision.mayBegin(startX: 12, velocity: CGPoint(x: -400, y: 0), canNavigateBack: false))
    }

    func testLeavesTheSystemBackGestureInChargeWhenHistoryExists() {
        XCTAssertFalse(ChatDrawerEdgeSwipeDecision.mayBegin(startX: 8, velocity: CGPoint(x: 500, y: 0), canNavigateBack: true))
    }

    func testRequiresDistanceVelocityDirectionAndWebApproval() {
        let enoughDistance = CGPoint(x: 80, y: 10)
        let enoughVelocity = CGPoint(x: 400, y: 20)
        XCTAssertTrue(ChatDrawerEdgeSwipeDecision.shouldOpen(translation: enoughDistance, velocity: enoughVelocity, webContentAllowsGesture: true))
        XCTAssertFalse(ChatDrawerEdgeSwipeDecision.shouldOpen(translation: CGPoint(x: 60, y: 0), velocity: enoughVelocity, webContentAllowsGesture: true))
        XCTAssertFalse(ChatDrawerEdgeSwipeDecision.shouldOpen(translation: enoughDistance, velocity: CGPoint(x: 300, y: 0), webContentAllowsGesture: true))
        XCTAssertFalse(ChatDrawerEdgeSwipeDecision.shouldOpen(translation: CGPoint(x: 80, y: 70), velocity: enoughVelocity, webContentAllowsGesture: true))
        XCTAssertFalse(ChatDrawerEdgeSwipeDecision.shouldOpen(translation: enoughDistance, velocity: enoughVelocity, webContentAllowsGesture: false))
    }
}
