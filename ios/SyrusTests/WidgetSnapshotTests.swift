import XCTest
@testable import Syrus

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

    private func snapshot(id: String, label: String, jobID: Int) -> SyrusWidgetSnapshot {
        .init(serverID: id, serverLabel: label, generatedAt: Date(timeIntervalSince1970: 100),
              running: [.init(id: jobID, title: "Job \(jobID)", state: "running", path: "/jobs/\(jobID)", updatedAt: Date(timeIntervalSince1970: 90))],
              recent: [], attention: [])
    }
}
