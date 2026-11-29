import XCTest
@testable import Syrus

final class RecordingSpotlightIndex: SpotlightIndexing {
    var indexed: [[SpotlightEntity]] = []
    var deleted: [[String]] = []
    var deletedAll = false

    func index(_ entities: [SpotlightEntity]) async throws { indexed.append(entities) }
    func delete(identifiers: [String]) async throws { deleted.append(identifiers) }
    func deleteAll() async throws { deletedAll = true }
}

@MainActor
final class SearchTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var index: RecordingSpotlightIndex!
    private let server = try! ServerURL.parse("https://syrus.example.com")

    override func setUp() {
        super.setUp()
        suite = "syrus.search.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        index = RecordingSpotlightIndex()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testParsesCanonicalIdentifiersAndForwardsPullRequestsAndFreeText() {
        let examples: [(String, String)] = [
            (" job-42 ", "/jobs/JOB-42"),
            ("EPIC 7", "/epics/EPIC-7"),
            ("WF-19", "/workflows/19"),
            ("chat_3", "/chats/3"),
            ("PR #123", "/search?query=PR%20%23123"),
            ("api repository", "/search?query=api%20repository"),
        ]

        for (input, expected) in examples {
            let result = SearchParser.destination(for: input, server: server)
            let path = result.map { $0.url.path + ($0.url.query.map { "?\($0)" } ?? "") }
            XCTAssertEqual(path, expected, input)
            XCTAssertNotNil(result.flatMap { DeepLinkRoute.parse($0.url) }, input)
        }
        XCTAssertNil(SearchParser.destination(for: "   ", server: server))
    }

    func testIndexesOnlySanitizedSupportedMetadataAndRanksExactIdentifiersFirst() async {
        let store = SpotlightStore(defaults: defaults, index: index, now: { Date(timeIntervalSince1970: 100) })
        await store.record(server: server, path: "/chats/7", pageTitle: "Secret conversation title")
        await store.record(server: server, path: "/jobs/JOB-70?tab=workflows", pageTitle: "Private prompt")
        await store.record(server: server, path: "/repositories/9", pageTitle: "acme/widgets · Syrus")
        await store.record(server: server, path: "/admin", pageTitle: "Never index me")

        XCTAssertEqual(store.entities.map(\.displayName), ["acme/widgets", "JOB-70", "Chat 7"])
        XCTAssertFalse(String(data: defaults.data(forKey: SpotlightStore.storageKey)!, encoding: .utf8)!.contains("Secret conversation"))
        XCTAssertEqual(store.results(matching: "JOB-70", server: server).first?.title, "JOB-70")
        XCTAssertEqual(store.results(matching: "widgets", server: server).first?.title, "acme/widgets")
        XCTAssertEqual(index.indexed.count, 3)
    }

    func testExpiresOldItemsAndCleansServerAndAllMetadata() async throws {
        let old = SpotlightEntity(
            serverOrigin: server.description,
            kind: .job,
            identifier: "JOB-1",
            displayName: "JOB-1",
            path: "/jobs/JOB-1",
            visitedAt: Date(timeIntervalSince1970: 0)
        )
        defaults.set(try JSONEncoder().encode([old]), forKey: SpotlightStore.storageKey)
        let store = SpotlightStore(defaults: defaults, index: index, now: { Date(timeIntervalSince1970: SpotlightEntity.lifetime + 10) })

        XCTAssertTrue(store.results(matching: "JOB", server: server).isEmpty)
        await store.record(server: server, path: "/jobs/JOB-2", pageTitle: nil)
        XCTAssertTrue(index.deleted.flatMap { $0 }.contains(old.id))
        await store.remove(server: server)
        XCTAssertTrue(store.entities.isEmpty)
        XCTAssertNil(defaults.data(forKey: SpotlightStore.storageKey))
        await store.removeAll()
        XCTAssertTrue(index.deletedAll)
    }

    func testStaleSpotlightResultCannotReAddRemovedServer() {
        let servers = ServerStore(defaults: defaults)
        servers.select(server)
        servers.forget(server)
        let model = AppModel(
            servers: servers,
            web: WebViewModel(monitorsNetwork: false),
            spotlight: SpotlightStore(defaults: defaults, index: index)
        )

        XCTAssertFalse(model.openSpotlight(url: URL(string: "https://syrus.example.com/jobs/JOB-4")!))
        XCTAssertNil(model.deepLinkPrompt)
        XCTAssertNil(servers.selected)
    }
}
