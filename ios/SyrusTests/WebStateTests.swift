import XCTest
@testable import Syrus

final class WebFailureTests: XCTestCase {
    private func classify(_ code: Int) -> WebFailure {
        WebFailure.classify(NSError(domain: NSURLErrorDomain, code: code))
    }

    func testOfflineAndTimeoutAreAttributedToTheNetwork() {
        XCTAssertEqual(classify(NSURLErrorNotConnectedToInternet).kind, .offline)
        XCTAssertEqual(classify(NSURLErrorTimedOut).kind, .timedOut)
        XCTAssertEqual(classify(NSURLErrorCannotFindHost).kind, .unreachable)
        for code in [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut, NSURLErrorCannotConnectToHost] {
            XCTAssertEqual(classify(code).source, .network)
        }
    }

    func testCertificateProblemsBlameTheServerAndRetryWontHelp() {
        for code in [NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateHasBadDate] {
            let failure = classify(code)
            XCTAssertEqual(failure.kind, .untrustedCertificate)
            XCTAssertEqual(failure.source, .server)
            XCTAssertFalse(failure.retryCanHelp)
        }
        XCTAssertEqual(classify(NSURLErrorSecureConnectionFailed).kind, .secureConnectionFailed)
    }

    func testHTTPStatusClassification() {
        XCTAssertEqual(WebFailure.classify(statusCode: 503)?.kind, .serverError(503))
        XCTAssertEqual(WebFailure.classify(statusCode: 503)?.source, .server)
        XCTAssertEqual(WebFailure.classify(statusCode: 401)?.kind, .authExpired(401))
        XCTAssertEqual(WebFailure.classify(statusCode: 403)?.source, .session)
        XCTAssertNil(WebFailure.classify(statusCode: 200))
        XCTAssertNil(WebFailure.classify(statusCode: 404))
    }

    func testRetryTitleAndOnlineRetryPolicy() {
        XCTAssertEqual(WebFailure(kind: .authExpired(401)).retryTitle, "Sign in again")
        XCTAssertEqual(WebFailure(kind: .unreachable).retryTitle, "Retry")
        XCTAssertTrue(WebFailure(kind: .offline).retriesWhenOnline)
        XCTAssertFalse(WebFailure(kind: .serverError(500)).retriesWhenOnline)
        XCTAssertEqual(WebFailure(kind: .contentCrashed).source, .app)
    }

    func testCancellationIsNotAFailure() {
        XCTAssertTrue(WebFailure.isCancellation(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))
        XCTAssertFalse(WebFailure.isCancellation(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)))
    }

    func testUnknownNavigationFailureDoesNotExposeSystemErrorDetails() {
        let secretBearingDetail = "request failed for https://user:password@example.com/private"
        let failure = WebFailure.classify(NSError(domain: "Example", code: 1, userInfo: [
            NSLocalizedDescriptionKey: secretBearingDetail,
        ]))

        XCTAssertFalse(failure.message.contains("password"))
        XCTAssertFalse(failure.message.contains("/private"))
    }

    func testEveryFailureHasSpokenSummary() {
        let kinds: [WebFailure.Kind] = [.offline, .timedOut, .unreachable, .untrustedCertificate,
                                        .secureConnectionFailed, .connectionLost, .serverError(500),
                                        .authExpired(401), .contentCrashed, .other("x")]
        for kind in kinds {
            let failure = WebFailure(kind: kind)
            XCTAssertFalse(failure.title.isEmpty)
            XCTAssertTrue(failure.spokenSummary.contains(failure.title))
        }
    }
}

@MainActor
final class WebViewModelStateTests: XCTestCase {
    private let server = try! ServerURL.parse("https://syrus.example.com")

    private func makeModel() -> WebViewModel {
        let model = WebViewModel(monitorsNetwork: false)
        model.load(server: server)
        return model
    }

    func testFailureThenRetryReturnsToLoading() {
        let model = makeModel()
        model.fail(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))
        XCTAssertEqual(model.state, .failed(WebFailure(kind: .timedOut)))
        model.reload()
        XCTAssertEqual(model.state, .loading)
    }

    func testCancelledNavigationDoesNotFail() {
        let model = makeModel()
        model.fail(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
        XCTAssertEqual(model.state, .loading)
    }

    func testRegainingConnectivityRetriesRecoverableFailures() {
        let model = makeModel()
        model.connectivityChanged(isOnline: false)
        model.fail(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
        XCTAssertFalse(model.isOnline)
        model.connectivityChanged(isOnline: true)
        XCTAssertTrue(model.isOnline)
        XCTAssertEqual(model.state, .loading)
    }

    func testRegainingConnectivityDoesNotRetryCertificateFailures() {
        let model = makeModel()
        model.connectivityChanged(isOnline: false)
        model.fail(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted))
        model.connectivityChanged(isOnline: true)
        XCTAssertEqual(model.state, .failed(WebFailure(kind: .untrustedCertificate)))
    }

    func testAuthExpiryShowsSessionFailureAndRetryRestartsAtServerRoot() {
        let model = makeModel()
        model.mainFrameResponded(statusCode: 401)
        XCTAssertEqual(model.state, .failed(WebFailure(kind: .authExpired(401))))
        model.reload()
        XCTAssertEqual(model.state, .loading)
    }

    func testAuthExpiryRejectsRepositorySyncThatFinishesAfterCleanup() async {
        let model = makeModel()
        var continuation: CheckedContinuation<String?, Never>?
        let started = expectation(description: "repository sync started")
        var received: [SpotlightRepository] = []
        model.onConfiguredRepositories = { _, repositories in received = repositories }
        let task = model.startConfiguredRepositorySync(for: server) {
            await withCheckedContinuation { pending in
                continuation = pending
                started.fulfill()
            }
        }
        await fulfillment(of: [started])

        model.mainFrameResponded(statusCode: 401)
        continuation?.resume(returning: #"[{"id":9,"slug":"private/widgets"}]"#)
        await task?.value

        XCTAssertTrue(received.isEmpty)
    }

    func testRepeatedContentCrashSurfacesAppFailure() {
        let model = makeModel()
        model.contentProcessTerminated()
        // First crash with a page in flight: transparently reload.
        XCTAssertEqual(model.state, .loading)
        model.contentProcessTerminated()
        // A second crash before any successful load is surfaced as an app problem.
        XCTAssertEqual(model.state, .failed(WebFailure(kind: .contentCrashed)))
    }

    func testResumeRetriesRecoverableFailureOnlyWhenOnline() {
        let model = makeModel()
        model.fail(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))
        model.resume()
        XCTAssertEqual(model.state, .loading)

        model.fail(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted))
        model.resume()
        XCTAssertEqual(model.state, .failed(WebFailure(kind: .untrustedCertificate)))
    }

    func testTearDownClearsFailure() {
        let model = makeModel()
        model.mainFrameResponded(statusCode: 503)
        model.tearDown()
        XCTAssertEqual(model.state, .idle)
    }
}

@MainActor
final class WebContainerMenuVisibilityTests: XCTestCase {
    func testNativeMenuIsOnlyHiddenAfterTheWebAppLoads() {
        XCTAssertTrue(WebContainerView.showsNativeMenu(for: .idle))
        XCTAssertTrue(WebContainerView.showsNativeMenu(for: .loading))
        XCTAssertTrue(WebContainerView.showsNativeMenu(for: .failed(WebFailure(kind: .offline))))
        XCTAssertFalse(WebContainerView.showsNativeMenu(for: .loaded))
    }
}

final class AppSettingsBridgeTests: XCTestCase {
    private let server = try! ServerURL.parse("https://syrus.example.com")

    func testPresentsSettingsOnlyForAnEmptyMainFrameMessageFromTheServerOrigin() {
        var presentations = 0
        let bridge = AppSettingsBridge(server: { self.server }, present: { presentations += 1 })

        bridge.receive(url: URL(string: "https://syrus.example.com/dashboard"), isMainFrame: true, body: NSNull())
        bridge.receive(url: URL(string: "https://evil.example.com/dashboard"), isMainFrame: true, body: NSNull())
        bridge.receive(url: URL(string: "https://syrus.example.com/frame"), isMainFrame: false, body: NSNull())
        bridge.receive(url: URL(string: "https://syrus.example.com/dashboard"), isMainFrame: true, body: ["unexpected": true])

        XCTAssertEqual(presentations, 1)
    }

    func testUsesTheCurrentServerWhenTheShellSwitchesOrigins() throws {
        var currentServer = server
        var presentations = 0
        let bridge = AppSettingsBridge(server: { currentServer }, present: { presentations += 1 })
        let replacement = try ServerURL.parse("https://replacement.example.com")
        let replacementURL = URL(string: "https://replacement.example.com/dashboard")!

        bridge.receive(url: replacementURL, isMainFrame: true, body: NSNull())
        currentServer = replacement
        bridge.receive(url: replacementURL, isMainFrame: true, body: NSNull())

        XCTAssertEqual(presentations, 1)
    }
}

@MainActor
final class AppModelServerSettingsTests: XCTestCase {
    func testIntakeDeepLinkSwitchesToItsConfiguredServerBeforeOpeningChat() async throws {
        let suite = "syrus.intake-server-switch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let shareSuite = "syrus.intake-server-switch.share.\(UUID().uuidString)"
        let shareDefaults = try XCTUnwrap(UserDefaults(suiteName: shareSuite))
        defer { shareDefaults.removePersistentDomain(forName: shareSuite) }
        let store = ServerStore(defaults: defaults, shareConfiguration: ShareConfiguration(defaults: shareDefaults))
        let target = try ServerURL.parse("target.example.com")
        let current = try ServerURL.parse("current.example.com")
        store.select(target)
        store.select(current)
        let web = WebViewModel(monitorsNetwork: false)
        let model = AppModel(servers: store, web: web, push: PushCoordinator(defaults: defaults))
        let url = try XCTUnwrap(URL(string: "syrus://intake?server=https://target.example.com&path=/chats/42"))

        await model.openIntakeURL(url)

        XCTAssertEqual(store.selected, target)
        XCTAssertEqual(web.server, target)
        XCTAssertEqual(web.webView.url?.path, "/chats/42")
    }

    func testIntakeDeepLinkRejectsAnUnconfiguredServer() async throws {
        let suite = "syrus.intake-unconfigured-server.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let shareSuite = "syrus.intake-unconfigured-server.share.\(UUID().uuidString)"
        let shareDefaults = try XCTUnwrap(UserDefaults(suiteName: shareSuite))
        defer { shareDefaults.removePersistentDomain(forName: shareSuite) }
        let store = ServerStore(defaults: defaults, shareConfiguration: ShareConfiguration(defaults: shareDefaults))
        let current = try ServerURL.parse("current.example.com")
        store.select(current)
        let web = WebViewModel(monitorsNetwork: false)
        let model = AppModel(servers: store, web: web, push: PushCoordinator(defaults: defaults))
        let url = try XCTUnwrap(URL(string: "syrus://intake?server=https://unknown.example&path=/chats/42"))

        await model.openIntakeURL(url)

        XCTAssertEqual(store.selected, current)
        XCTAssertNil(web.server)
    }

    func testOpenSettingsNavigatesDirectlyFromDiagnostics() {
        let suite = "syrus.settings-navigation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(
            servers: ServerStore(defaults: defaults),
            web: WebViewModel(monitorsNetwork: false),
            push: PushCoordinator(defaults: defaults)
        )
        model.showsDiagnostics = true

        model.openServerSettings()

        XCTAssertTrue(model.showsServerSettings)
        XCTAssertFalse(model.showsDiagnostics)
    }

    func testWebBridgePresentsAppSettings() {
        let suite = "syrus.app-settings-navigation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let web = WebViewModel(monitorsNetwork: false)
        let model = AppModel(
            servers: ServerStore(defaults: defaults),
            web: web,
            push: PushCoordinator(defaults: defaults)
        )
        model.showsDiagnostics = true
        model.showsServerSettings = true

        web.openAppSettings()

        XCTAssertTrue(model.showsAppSettings)
        XCTAssertFalse(model.showsDiagnostics)
        XCTAssertFalse(model.showsServerSettings)
    }

    func testChangingServerResetsShellAndPersistsNewSelection() async throws {
        let suite = "syrus.server-switch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ServerStore(defaults: defaults)
        let original = try ServerURL.parse("old.example.com")
        let replacement = try ServerURL.parse("new.example.com")
        store.select(original)
        let web = WebViewModel(monitorsNetwork: false)
        web.load(server: original)
        let model = AppModel(
            servers: store,
            web: web,
            push: PushCoordinator(defaults: defaults)
        )
        model.showsServerSettings = true

        await model.changeServer(to: replacement)

        XCTAssertEqual(store.selected, replacement)
        XCTAssertEqual(ServerStore(defaults: defaults).selected, replacement)
        XCTAssertEqual(web.state, .idle)
        XCTAssertFalse(model.showsServerSettings)
    }
}
