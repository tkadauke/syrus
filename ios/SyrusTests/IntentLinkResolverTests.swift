import XCTest
@testable import Syrus

final class IntentLinkResolverTests: XCTestCase {
    private let selected = try! ServerURL.parse("https://syrus.example.com")
    private let other = try! ServerURL.parse("https://other.example.com")

    func testResolvesEveryReadOnlyDestinationThroughTheUniversalLinkAllowlist() throws {
        let examples: [(IntentLinkResolver.Destination, String)] = [
            (.approvals, "https://syrus.example.com/permissions/inbox"),
            (.runningJobs, "https://syrus.example.com/dashboard/jobs?state=running"),
            (.repositoryHealth, "https://syrus.example.com/repositories"),
            (.job(" job-42 "), "https://syrus.example.com/jobs/JOB-42"),
            (.newChat, "https://syrus.example.com/chats/new"),
        ]

        for (destination, expected) in examples {
            let url = try IntentLinkResolver.resolve(destination: destination, requestedServer: nil, selectedServer: selected)
            XCTAssertEqual(url.absoluteString, expected)
            XCTAssertNotNil(DeepLinkRoute.parse(url))
        }
    }

    func testExplicitServerDisambiguatesTheSameJobIdentifierAcrossServers() throws {
        let url = try IntentLinkResolver.resolve(destination: .job("JOB-9"), requestedServer: other, selectedServer: selected)
        XCTAssertEqual(url.absoluteString, "https://other.example.com/jobs/JOB-9")
    }

    func testRequiresConfigurationAndHTTPS() throws {
        XCTAssertThrowsError(try IntentLinkResolver.resolve(destination: .approvals, requestedServer: nil, selectedServer: nil)) {
            XCTAssertEqual($0 as? IntentLinkResolver.ResolutionError, .serverNotConfigured)
        }
        let local = try ServerURL.parse("http://localhost:3000")
        XCTAssertThrowsError(try IntentLinkResolver.resolve(destination: .newChat, requestedServer: local, selectedServer: nil)) {
            XCTAssertEqual($0 as? IntentLinkResolver.ResolutionError, .serverMustUseHTTPS)
        }
    }

    func testRejectsNoncanonicalJobIdentifiers() {
        for identifier in ["42", "JOB-", "EPIC-42", "JOB-4/../admin"] {
            XCTAssertThrowsError(try IntentLinkResolver.resolve(destination: .job(identifier), requestedServer: selected, selectedServer: nil)) {
                XCTAssertEqual($0 as? IntentLinkResolver.ResolutionError, .invalidJobIdentifier)
            }
        }
    }
}
