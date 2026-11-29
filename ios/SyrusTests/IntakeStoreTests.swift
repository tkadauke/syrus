import XCTest
@testable import Syrus

final class IntakeStoreTests: XCTestCase {
    private var root: URL!
    private var now: Date!
    private var store: IntakeStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        now = Date(timeIntervalSince1970: 1_700_000_000)
        store = try IntakeStore(root: root, policy: ChatAttachmentPolicy(), now: { self.now })
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testStableIdentifierMakesDuplicateStagingIdempotent() throws {
        let id = UUID()
        let first = try store.stageText("first", serverOrigin: "https://syrus.example", id: id)
        let duplicate = try store.stageText("second", serverOrigin: "https://syrus.example", id: id)
        XCTAssertEqual(first, duplicate)
        XCTAssertEqual(try store.items(forServerOrigin: "https://syrus.example").map(\.id), [id])
    }

    func testItemsAreOriginScopedAndSurviveUntilAcknowledged() throws {
        let item = try store.stageURL(try XCTUnwrap(URL(string: "https://example.com/a")), serverOrigin: "https://one.example")
        XCTAssertTrue(try store.items(forServerOrigin: "https://two.example").isEmpty)
        XCTAssertEqual(try store.items(forServerOrigin: "https://one.example").map(\.id), [item.id])
        try store.acknowledge(item.id, serverOrigin: "https://two.example")
        XCTAssertEqual(try store.items(forServerOrigin: "https://one.example").count, 1)
        try store.acknowledge(item.id, serverOrigin: "https://one.example")
        XCTAssertTrue(try store.items(forServerOrigin: "https://one.example").isEmpty)
    }

    func testExpiredItemsAreCleanedUp() throws {
        try store.stageText("old", serverOrigin: "https://syrus.example")
        now = now.addingTimeInterval(IntakeStore.lifetime + 1)
        XCTAssertTrue(try store.items(forServerOrigin: "https://syrus.example").isEmpty)
    }

    func testRejectsUnsupportedAndOversizedFiles() throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let executable = temporary.appendingPathComponent("payload.exe")
        try Data("bad".utf8).write(to: executable)
        XCTAssertThrowsError(try store.stageFile(at: executable, name: "payload.exe", mimeType: "application/octet-stream", serverOrigin: "https://syrus.example")) {
            XCTAssertEqual($0 as? IntakeStore.StoreError, .unsupportedType)
        }

        let large = temporary.appendingPathComponent("large.txt")
        FileManager.default.createFile(atPath: large.path, contents: nil)
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64(IntakeStore.maximumItemBytes + 1))
        try handle.close()
        XCTAssertThrowsError(try store.stageFile(at: large, name: "large.txt", mimeType: "text/plain", serverOrigin: "https://syrus.example")) {
            XCTAssertEqual($0 as? IntakeStore.StoreError, .itemTooLarge)
        }
    }

    func testWalkthroughIsChunkReadableAndRemovedAfterAcknowledgement() throws {
        let movie = root.appendingPathComponent("recording.mov")
        try Data("quicktime".utf8).write(to: movie)
        let item = try store.stageWalkthrough(at: movie, name: "Walkthrough.mov", mimeType: "video/quicktime", serverOrigin: "https://syrus.example", chatPath: "/chats/7")
        XCTAssertEqual(item.kind, .walkthrough)
        XCTAssertEqual(try store.dataChunk(for: item.id, serverOrigin: "https://syrus.example", offset: 2, length: 4), Data("ickt".utf8))
        try store.acknowledge(item.id, serverOrigin: "https://syrus.example")
        XCTAssertNil(try store.dataChunk(for: item.id, serverOrigin: "https://syrus.example", offset: 0, length: 4))
    }
}
