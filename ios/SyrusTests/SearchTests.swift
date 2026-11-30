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
final class PausingSpotlightIndex: SpotlightIndexing {
    private(set) var identifiers: Set<String> = []
    private var pausedDelete: CheckedContinuation<Void, Never>?
    private var pausesNextDelete = true
    var onDeletePaused: (() -> Void)?

    func index(_ entities: [SpotlightEntity]) async throws {
        identifiers.formUnion(entities.map(\.id))
    }

    func delete(identifiers: [String]) async throws {
        if pausesNextDelete {
            pausesNextDelete = false
            await withCheckedContinuation { continuation in
                pausedDelete = continuation
                onDeletePaused?()
            }
        }
        self.identifiers.subtract(identifiers)
    }

    func deleteAll() async throws { identifiers = [] }

    func resumeDelete() {
        pausedDelete?.resume()
        pausedDelete = nil
    }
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

    func testLocalizesFormattedQueryTitles() throws {
        let appBundle = Bundle(for: AppDelegate.self)
        let path = try XCTUnwrap(appBundle.path(forResource: "de", ofType: "lproj"))
        let german = try XCTUnwrap(Bundle(path: path))

        XCTAssertEqual(SearchParser.destination(for: "widgets", server: server, bundle: german)?.title, "Nach „widgets“ suchen")
        XCTAssertEqual(SearchParser.destination(for: "#123", server: server, bundle: german)?.title, "Nach Pull Request #123 suchen")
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

    func testReconcilesConfiguredRepositoriesUsingOnlyIDsAndSlugs() async {
        let store = SpotlightStore(defaults: defaults, index: index, now: { Date(timeIntervalSince1970: 100) })
        await store.syncRepositories(server: server, repositories: [
            SpotlightRepository(id: 9, slug: "acme/widgets"),
            SpotlightRepository(id: 10, slug: "private/service"),
        ])

        XCTAssertEqual(store.results(matching: "widgets", server: server).first?.url.path, "/repositories/9")
        XCTAssertEqual(store.entities.map(\.displayName), ["acme/widgets", "private/service"])
        let stored = try! XCTUnwrap(defaults.data(forKey: SpotlightStore.storageKey))
        XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains("prompt"))

        await store.syncRepositories(server: server, repositories: [SpotlightRepository(id: 10, slug: "private/service")])
        XCTAssertNil(store.entities.first { $0.identifier == "REPOSITORY-9" })
        XCTAssertTrue(index.deleted.flatMap { $0 }.contains("\(server.description)|repository|REPOSITORY-9"))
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

    func testCleanupWinsWhenAnAdmittedWriteIsSuspendedInsideTheIndex() async {
        let pausingIndex = PausingSpotlightIndex()
        let deletePaused = expectation(description: "record delete paused")
        pausingIndex.onDeletePaused = { deletePaused.fulfill() }
        let store = SpotlightStore(defaults: defaults, index: pausingIndex)
        let record = Task {
            await store.record(server: server, path: "/jobs/JOB-9", pageTitle: "Private title")
        }
        await fulfillment(of: [deletePaused])

        store.invalidateWrites(for: server)
        let cleanup = Task { await store.remove(server: server) }
        await Task.yield()
        pausingIndex.resumeDelete()
        await record.value
        await cleanup.value

        XCTAssertTrue(store.entities.isEmpty)
        XCTAssertTrue(pausingIndex.identifiers.isEmpty)
        XCTAssertNil(defaults.data(forKey: SpotlightStore.storageKey))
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

    func testForgottenServerRejectsRepositorySyncThatFinishesAfterCleanup() async {
        let servers = ServerStore(defaults: defaults)
        servers.select(server)
        let web = WebViewModel(monitorsNetwork: false)
        let spotlight = SpotlightStore(defaults: defaults, index: index)
        let model = AppModel(servers: servers, web: web, spotlight: spotlight)
        web.load(server: server)
        var continuation: CheckedContinuation<String?, Never>?
        let started = expectation(description: "repository sync started")
        let task = web.startConfiguredRepositorySync(for: server) {
            await withCheckedContinuation { pending in
                continuation = pending
                started.fulfill()
            }
        }
        await fulfillment(of: [started])

        servers.forget(server)
        continuation?.resume(returning: #"[{"id":9,"slug":"private/widgets"}]"#)
        await task?.value
        web.onPageVisited?(server, "/jobs/JOB-9", "Private title")
        web.onConfiguredRepositories?(server, [SpotlightRepository(id: 9, slug: "private/widgets")])
        await Task.yield()

        XCTAssertTrue(spotlight.entities.isEmpty)
        XCTAssertNil(defaults.data(forKey: SpotlightStore.storageKey))
        _ = model
    }
}
