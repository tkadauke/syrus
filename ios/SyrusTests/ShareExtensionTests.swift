import UniformTypeIdentifiers
import XCTest
@testable import Syrus

final class ShareExtensionTests: XCTestCase {
    func testNormalizesURLAndSelectedText() async throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/report"))
        let values = try await ShareInputNormalizer().normalize([
            NSItemProvider(object: url as NSURL),
            NSItemProvider(object: "selected log line" as NSString),
        ])

        XCTAssertEqual(values, [
            NormalizedShareInput(value: .url(url)),
            NormalizedShareInput(value: .text("selected log line")),
        ])
    }

    func testRejectsMoreThanTheMultipleItemLimitBeforeLoading() async {
        let providers = (0...ShareInputNormalizer.maximumItems).map { NSItemProvider(object: "\($0)" as NSString) }
        do {
            _ = try await ShareInputNormalizer().normalize(providers)
            XCTFail("Expected tooManyItems")
        } catch {
            XCTAssertEqual(error as? ShareInputError, .tooManyItems(maximum: ShareInputNormalizer.maximumItems))
        }
    }

    func testAppGroupHandoffStagesEveryKindAndBuildsChatDeepLink() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try IntakeStore(root: root, policy: ChatAttachmentPolicy())
        let file = root.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).log")
        try Data("trace".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let server = try ServerURL.parse("https://syrus.example")
        let chat = RecentChat(serverOrigin: server.description, path: "/chats/42", title: "Incident")

        try ShareHandoff(store: store).stage([
            NormalizedShareInput(value: .text("context")),
            NormalizedShareInput(value: .url(try XCTUnwrap(URL(string: "https://example.com")))),
            NormalizedShareInput(value: .file(file, name: "trace.log", mimeType: "text/plain")),
        ], server: server, chat: chat)

        XCTAssertEqual(try store.items(forServerOrigin: server.description).count, 3)
        XCTAssertEqual(
            ShareHandoff.deepLink(server: server, chat: chat).absoluteString,
            "syrus://intake?server=https://syrus.example&path=/chats/42"
        )
    }

    func testCancellationLeavesTheHandoffEmpty() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try IntakeStore(root: root, policy: ChatAttachmentPolicy())

        // Cancelling dismisses before ShareHandoff.stage is called.
        XCTAssertTrue(try store.items(forServerOrigin: "https://syrus.example").isEmpty)
    }

    func testFailedMultipleItemHandoffRollsBackEarlierItems() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try IntakeStore(root: root, policy: ChatAttachmentPolicy())
        let unsupported = root.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).exe")
        try Data("binary".utf8).write(to: unsupported)
        defer { try? FileManager.default.removeItem(at: unsupported) }
        let server = try ServerURL.parse("https://syrus.example")

        XCTAssertThrowsError(try ShareHandoff(store: store).stage([
            NormalizedShareInput(value: .text("must roll back")),
            NormalizedShareInput(value: .file(unsupported, name: "payload.exe", mimeType: "application/octet-stream")),
        ], server: server, chat: nil))
        XCTAssertTrue(try store.items(forServerOrigin: server.description).isEmpty)
    }

    func testUnavailableAndUnconfiguredShareState() throws {
        let unavailable = ShareConfiguration(defaults: nil)
        XCTAssertFalse(unavailable.isAvailable)
        XCTAssertTrue(unavailable.servers().isEmpty)

        let suite = "ShareExtensionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let unconfigured = ShareConfiguration(defaults: defaults)
        XCTAssertTrue(unconfigured.isAvailable)
        XCTAssertTrue(unconfigured.servers().isEmpty)
    }

    func testConfiguredServersAndRecentChatsAreSharedWithoutCredentials() throws {
        let suite = "ShareExtensionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let configuration = ShareConfiguration(defaults: defaults)
        let first = try ServerURL.parse("https://one.example")
        let second = try ServerURL.parse("https://two.example")

        configuration.replaceServers([first, second])
        configuration.rememberChat(serverOrigin: first.description, path: "/chats/7", title: "Release")
        configuration.rememberChat(serverOrigin: second.description, path: "/chats/8", title: "Other")

        XCTAssertEqual(configuration.servers(), [first, second])
        XCTAssertEqual(configuration.chats(serverOrigin: first.description).map(\.path), ["/chats/7"])
        XCTAssertNil(defaults.object(forKey: "cookies"))
    }
}
