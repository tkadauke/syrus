import XCTest
@testable import Syrus

final class DeepLinkRouteTests: XCTestCase {
    private let selected = try! ServerURL.parse("https://syrus.example.com")
    private let other = try! ServerURL.parse("https://other.example.com")

    func testAcceptsSupportedRoutesAndKeepsOnlyAllowlistedQueryItems() {
        let examples = [
            ("/jobs/JOB-42?tab=workflows&workflows_page=2&token=secret", "/jobs/JOB-42?tab=workflows&workflows_page=2"),
            ("/chats/7?message_id=9&redirect=https://evil.example", "/chats/7?message_id=9"),
            ("/epics/EPIC-3?tab=jobs", "/epics/EPIC-3?tab=jobs"),
            ("/workflows/12?token=secret", "/workflows/12"),
            ("/repositories/5?tab=delivery", "/repositories/5?tab=delivery"),
            ("/repositories", "/repositories"),
            ("/dashboard/jobs?state=running&token=secret", "/dashboard/jobs?state=running"),
            ("/chats/new?token=secret", "/chats/new"),
            ("/permissions/inbox?page=2", "/permissions/inbox?page=2"),
            ("/notifications?page=3", "/notifications?page=3"),
            ("/search?query=JOB-42&token=secret", "/search?query=JOB-42"),
        ]

        for (input, expected) in examples {
            let route = DeepLinkRoute.parse(URL(string: "https://syrus.example.com\(input)")!)
            XCTAssertEqual(route?.server, selected, input)
            XCTAssertEqual(route?.path, expected, input)
        }
    }

    func testRejectsUntrustedOrUnsupportedURLsForSafari() {
        let rejected = [
            "http://syrus.example.com/jobs/1",
            "https://user:password@syrus.example.com/jobs/1",
            "https://syrus.example.com/jobs/1#workflow-2",
            "https://syrus.example.com/admin",
            "https://syrus.example.com/jobs",
            "https://syrus.example.com/chats/not-a-number",
            "custom://syrus.example.com/jobs/1",
        ]

        for input in rejected { XCTAssertNil(DeepLinkRoute.parse(URL(string: input)!), input) }
    }

    func testRoutesCurrentKnownAndUnknownServersWithoutSilentSwitching() {
        let current = URL(string: "https://syrus.example.com/jobs/1")!
        let known = URL(string: "https://other.example.com/jobs/1")!
        let unknown = URL(string: "https://new.example.com/jobs/1")!

        XCTAssertEqual(DeepLinkRouter.decide(url: current, selected: selected, knownServers: [selected, other]), .open(DeepLinkRoute.parse(current)!))
        XCTAssertEqual(DeepLinkRouter.decide(url: known, selected: selected, knownServers: [selected, other]), .confirmServerSwitch(DeepLinkRoute.parse(known)!))
        XCTAssertEqual(DeepLinkRouter.decide(url: unknown, selected: selected, knownServers: [selected, other]), .offerServerAddition(DeepLinkRoute.parse(unknown)!))
        XCTAssertEqual(DeepLinkRouter.decide(url: URL(string: "https://syrus.example.com/help")!, selected: selected, knownServers: [selected]), .openInSafari)
    }

    func testColdLaunchOffersToAddServerRatherThanOpeningSilently() {
        let url = URL(string: "https://syrus.example.com/notifications")!
        XCTAssertEqual(DeepLinkRouter.decide(url: url, selected: nil, knownServers: []), .offerServerAddition(DeepLinkRoute.parse(url)!))
    }
}
@MainActor
final class DeepLinkLifecycleTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        suite = "syrus.deep-links.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testWarmLaunchLoadsAllowlistedPathOnCurrentServer() throws {
        let store = ServerStore(defaults: defaults)
        let server = try ServerURL.parse("https://syrus.example.com")
        store.select(server)
        let web = WebViewModel(monitorsNetwork: false)
        let model = AppModel(servers: store, web: web)

        XCTAssertTrue(model.open(url: URL(string: "https://syrus.example.com/jobs/JOB-9?tab=workflows&secret=no")!))
        XCTAssertEqual(web.server, server)
        XCTAssertEqual(web.webView.url?.absoluteString, "https://syrus.example.com/jobs/JOB-9?tab=workflows")
        XCTAssertNil(model.deepLinkPrompt)
    }

    func testColdLaunchWaitsForConfirmationBeforeAddingServer() {
        let store = ServerStore(defaults: defaults)
        let web = WebViewModel(monitorsNetwork: false)
        let model = AppModel(servers: store, web: web)

        XCTAssertTrue(model.open(url: URL(string: "https://new.example.com/notifications")!))
        XCTAssertEqual(model.deepLinkPrompt?.kind, .addServer)
        XCTAssertNil(store.selected)
        XCTAssertNil(web.server)
    }

    func testWarmLaunchWaitsForConfirmationBeforeKnownServerSwitch() throws {
        let store = ServerStore(defaults: defaults)
        let selected = try ServerURL.parse("https://syrus.example.com")
        let other = try ServerURL.parse("https://other.example.com")
        store.select(other)
        store.select(selected)
        let model = AppModel(servers: store, web: WebViewModel(monitorsNetwork: false))

        XCTAssertTrue(model.open(url: URL(string: "https://other.example.com/chats/7")!))
        XCTAssertEqual(model.deepLinkPrompt?.kind, .switchServer)
        XCTAssertEqual(store.selected, selected)
    }
}

