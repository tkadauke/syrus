import XCTest
@testable import Syrus

@MainActor
private final class WidgetSnapshotPerformer: WebRequestPerforming {
    private(set) var requestCount = 0
    private var responses: [Int: CheckedContinuation<WebResponse?, Error>] = [:]

    func perform(method: String, path: String, jsonBody: [String: Any]) async throws -> WebResponse? {
        let request = requestCount
        requestCount += 1
        return try await withCheckedThrowingContinuation { responses[request] = $0 }
    }

    func complete(_ request: Int, with response: WebResponse) {
        responses.removeValue(forKey: request)?.resume(returning: response)
    }
}

@MainActor
final class WidgetSnapshotTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "WidgetSnapshotTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testStoresCredentialFreeSnapshotsPerServerAndSelectsLatest() throws {
        let first = snapshot(id: "one", label: "one.example", jobID: 1)
        let second = snapshot(id: "two", label: "two.example", jobID: 2)

        SyrusWidgetSnapshotStore.save(first, defaults: defaults)
        SyrusWidgetSnapshotStore.save(second, defaults: defaults)

        XCTAssertEqual(SyrusWidgetSnapshotStore.load(defaults: defaults), [second, first])
        XCTAssertEqual(SyrusWidgetSnapshotStore.selected(defaults: defaults), second)
        let encoded = try XCTUnwrap(defaults.data(forKey: SyrusWidgetSnapshotStore.snapshotsKey))
        let text = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(text.localizedCaseInsensitiveContains("token"))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("cookie"))
    }

    func testRemovingSelectedServerDoesNotExposeAnotherServersSnapshot() {
        let first = snapshot(id: "one", label: "one.example", jobID: 1)
        let second = snapshot(id: "two", label: "two.example", jobID: 2)
        SyrusWidgetSnapshotStore.save(first, defaults: defaults)
        SyrusWidgetSnapshotStore.save(second, defaults: defaults)

        SyrusWidgetSnapshotStore.remove(serverID: "two", defaults: defaults)
        XCTAssertNil(SyrusWidgetSnapshotStore.selected(defaults: defaults))
        SyrusWidgetSnapshotStore.select(serverID: "one", defaults: defaults)
        XCTAssertEqual(SyrusWidgetSnapshotStore.selected(defaults: defaults), first)
        SyrusWidgetSnapshotStore.remove(serverID: "one", defaults: defaults)
        XCTAssertNil(SyrusWidgetSnapshotStore.selected(defaults: defaults))
    }

    func testDeepLinkUsesExistingJobRouteWithoutEmbeddingServer() throws {
        let link = try XCTUnwrap(snapshot(id: "one", label: "one.example", jobID: 42).deepLink(for: "/jobs/42"))
        XCTAssertEqual(link.scheme, "syrus")
        XCTAssertEqual(URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "/jobs/42")
        XCTAssertFalse(link.absoluteString.contains("one.example"))
    }

    func testDeepLinkRejectsMalformedSnapshotPaths() {
        let subject = snapshot(id: "one", label: "one.example", jobID: 42)

        XCTAssertNil(subject.deepLink(for: "jobs/42"))
        XCTAssertNil(subject.deepLink(for: "//example.com/jobs/42"))
        XCTAssertNil(subject.deepLink(for: "/jobs/\u{0}42"))
    }

    func testOlderSuccessCannotRestoreSnapshotAfterNewerUnauthorizedResponse() async throws {
        let server = try ServerURL.parse("https://one.example")
        let serverID = PushRegistrationService.serverIdentifier(for: server)
        let performer = WidgetSnapshotPerformer()
        let updater = WidgetSnapshotUpdater(defaults: defaults, reloadTimelines: {})

        let older = Task { await updater.refresh(server: server, via: performer) }
        await waitForRequests(1, from: performer)
        let newer = Task { await updater.refresh(server: server, via: performer) }
        await waitForRequests(2, from: performer)

        performer.complete(1, with: .init(status: 401, body: ""))
        await newer.value
        performer.complete(0, with: .init(status: 200, body: snapshotPayload(jobID: 42)))
        await older.value

        XCTAssertFalse(SyrusWidgetSnapshotStore.load(defaults: defaults).contains { $0.serverID == serverID })
        XCTAssertNil(SyrusWidgetSnapshotStore.selected(defaults: defaults))
    }

    func testResponseIsDiscardedWhenItsServerIsNoLongerSelected() async throws {
        let server = try ServerURL.parse("https://one.example")
        let performer = WidgetSnapshotPerformer()
        let updater = WidgetSnapshotUpdater(defaults: defaults, reloadTimelines: {})
        var selected = true

        let refresh = Task {
            await updater.refresh(server: server, via: performer, remainsSelected: { selected })
        }
        await waitForRequests(1, from: performer)
        selected = false
        performer.complete(0, with: .init(status: 200, body: snapshotPayload(jobID: 42)))
        await refresh.value

        XCTAssertTrue(SyrusWidgetSnapshotStore.load(defaults: defaults).isEmpty)
    }

    private func waitForRequests(_ count: Int, from performer: WidgetSnapshotPerformer) async {
        while performer.requestCount < count { await Task.yield() }
    }

    private func snapshotPayload(jobID: Int) -> String {
        """
        {"generated_at":"2026-11-29T12:00:00Z","running":[{"id":\(jobID),"title":"Job \(jobID)","state":"running","path":"/jobs/\(jobID)","updated_at":"2026-11-29T11:59:00Z"}],"recent":[],"attention":[]}
        """
    }

    private func snapshot(id: String, label: String, jobID: Int) -> SyrusWidgetSnapshot {
        .init(serverID: id, serverLabel: label, generatedAt: Date(timeIntervalSince1970: 100),
              running: [.init(id: jobID, title: "Job \(jobID)", state: "running", path: "/jobs/\(jobID)", updatedAt: Date(timeIntervalSince1970: 90))],
              recent: [], attention: [])
    }
}
