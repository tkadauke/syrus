import UserNotifications
import XCTest
@testable import Syrus

@MainActor
private final class FakePerformer: WebRequestPerforming {
    var statuses: [Int?] = []
    /// Bodies returned alongside statuses, in order; missing entries mean "".
    var bodies: [String] = []
    var requestStarted: AsyncGate?
    var responseGate: AsyncGate?
    private(set) var requests: [(method: String, path: String, body: [String: Any])] = []

    func perform(method: String, path: String, jsonBody: [String: Any]) async throws -> WebResponse? {
        requests.append((method, path, jsonBody))
        requestStarted?.open()
        if let responseGate { await responseGate.wait() }
        let status = statuses.isEmpty ? 201 : statuses.removeFirst()
        let body = bodies.isEmpty ? "" : bodies.removeFirst()
        return status.map { WebResponse(status: $0, body: body) }
    }
}

@MainActor
private final class AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

@MainActor
private final class FakeDeliveredNotificationManager: DeliveredNotificationManaging {
    var delivered: [DeliveredNotification] = []
    private(set) var removed: [String] = []
    private(set) var badgeCounts: [Int] = []

    func deliveredNotifications() async -> [DeliveredNotification] { delivered }
    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) { removed.append(contentsOf: identifiers) }
    func setBadgeCount(_ count: Int) async throws { badgeCounts.append(count) }
}

@MainActor
final class PushTests: XCTestCase {
    private let server = try! ServerURL.parse("https://syrus.example.com")
    private func makeService(token: String? = "abcd") -> PushRegistrationService {
        PushRegistrationService(
            info: .init(bundleID: "app.syrus.ios", apnsEnvironment: "sandbox", deviceName: "Phone", appVersion: "0.1.0", osVersion: "17.0"),
            token: token
        )
    }

    func testTokenIsHexEncoded() {
        XCTAssertEqual(DeviceToken.hexString(from: Data([0x00, 0xAB, 0x0F, 0xFF])), "00ab0fff")
    }

    func testRegistersOnceThenSkipsWhileUnchanged() async {
        let service = makeService()
        let performer = FakePerformer()

        let first = await service.syncIfNeeded(server: server, via: performer)
        let second = await service.syncIfNeeded(server: server, via: performer)

        XCTAssertTrue(first)
        XCTAssertTrue(second)
        XCTAssertEqual(performer.requests.count, 1)
        XCTAssertEqual(performer.requests[0].method, "POST")
        XCTAssertEqual(performer.requests[0].path, "/api/v1/app/mobile_devices")
        XCTAssertEqual(performer.requests[0].body["token"] as? String, "abcd")
        XCTAssertEqual(performer.requests[0].body["apns_environment"] as? String, "sandbox")
        XCTAssertEqual(performer.requests[0].body["bundle_id"] as? String, "app.syrus.ios")
        XCTAssertEqual(performer.requests[0].body["server_identifier"] as? String, PushRegistrationService.serverIdentifier(for: server))
    }

    func testRetriesWhenSignedOutOrPageNotReady() async {
        let service = makeService()
        let performer = FakePerformer()
        performer.statuses = [nil, 401, 201]

        let outcomes = [
            await service.syncIfNeeded(server: server, via: performer),
            await service.syncIfNeeded(server: server, via: performer),
            await service.syncIfNeeded(server: server, via: performer),
        ]
        XCTAssertEqual(outcomes, [false, false, true])
        XCTAssertEqual(performer.requests.count, 3)
    }

    func testRotatedTokenAndSwitchedServerReRegister() async throws {
        let service = makeService()
        let performer = FakePerformer()
        _ = await service.syncIfNeeded(server: server, via: performer)
        service.update(token: "ef01")
        _ = await service.syncIfNeeded(server: server, via: performer)
        _ = await service.syncIfNeeded(server: try ServerURL.parse("other.example.com"), via: performer)

        XCTAssertEqual(performer.requests.count, 3)
    }

    func testNoTokenMeansNoRequest() async {
        let performer = FakePerformer()
        let synced = await makeService(token: nil).syncIfNeeded(server: server, via: performer)
        XCTAssertFalse(synced)
        XCTAssertTrue(performer.requests.isEmpty)
    }

    func testUnregisterSendsDeleteWithToken() async {
        let service = makeService()
        let performer = FakePerformer()
        await service.unregister(via: performer)

        XCTAssertEqual(performer.requests.first?.method, "DELETE")
        XCTAssertEqual(performer.requests.first?.path, "/api/v1/app/mobile_devices/unregister")
        XCTAssertEqual(performer.requests.first?.body["token"] as? String, "abcd")
    }

    func testNotificationRouteAcceptsOnlySameOriginPaths() {
        func payload(_ path: Any) -> [AnyHashable: Any] { ["aps": [:], "syrus": ["target_path": path]] }
        XCTAssertEqual(NotificationRoute.targetPath(from: payload("/jobs/12")), "/jobs/12")
        XCTAssertNil(NotificationRoute.targetPath(from: payload("//evil.example.com")))
        XCTAssertNil(NotificationRoute.targetPath(from: payload("https://evil.example.com")))
        XCTAssertNil(NotificationRoute.targetPath(from: payload(42)))
        XCTAssertNil(NotificationRoute.targetPath(from: ["aps": [:]]))
    }

    func testActionContractDecodesAllowlistedActionsForSelectedServer() {
        let serverID = PushRegistrationService.serverIdentifier(for: server)
        let payload: [AnyHashable: Any] = ["syrus": [
            "server_id": serverID,
            "action_contract": [
                "version": 1,
                "actions": [
                    ["id": "open_job", "entity_id": "12", "target": "/jobs/12"],
                    ["id": "approve", "entity_id": "12"],
                ],
            ],
        ]]

        let contract = NotificationActionContract.decode(
            from: payload,
            categoryIdentifier: "SYRUS_ACTIONS_V1_OPEN_JOB_APPROVE",
            selectedServerID: serverID
        )
        XCTAssertEqual(contract?.action(for: "approve")?.target, "/jobs/12?notification_action=approve")
    }

    func testActionContractRejectsMalformedUnknownAndCrossServerData() throws {
        let serverID = PushRegistrationService.serverIdentifier(for: server)
        func payload(actionID: String = "approve", entityID: String = "12", origin: String = serverID) -> [AnyHashable: Any] {
            ["syrus": ["server_id": origin, "action_contract": [
                "version": 1,
                "actions": [["id": actionID, "entity_id": entityID]],
            ]]]
        }

        XCTAssertNil(NotificationActionContract.decode(from: payload(origin: "0"), categoryIdentifier: "SYRUS_ACTIONS_V1_APPROVE", selectedServerID: serverID))
        XCTAssertNil(NotificationActionContract.decode(from: payload(actionID: "delete_job"), categoryIdentifier: "SYRUS_ACTIONS_V1_DELETE_JOB", selectedServerID: serverID))
        XCTAssertNil(NotificationActionContract.decode(from: payload(entityID: "../12"), categoryIdentifier: "SYRUS_ACTIONS_V1_APPROVE", selectedServerID: serverID))
        XCTAssertNil(NotificationActionContract.decode(from: payload(), categoryIdentifier: "SYRUS_ACTIONS_V1_RETRY", selectedServerID: serverID))
    }

    func testDefaultTapRoutesOnlyForTheSelectedServer() throws {
        let defaults = UserDefaults(suiteName: #function)!
        defaults.removePersistentDomain(forName: #function)
        let coordinator = PushCoordinator(defaults: defaults)
        let serverID = PushRegistrationService.serverIdentifier(for: server)
        let otherServer = try ServerURL.parse("https://other.example.com")
        let payload: [AnyHashable: Any] = ["syrus": [
            "server_id": serverID,
            "notification_id": 13,
            "target_path": "/jobs/13",
        ]]

        XCTAssertNil(coordinator.notificationTapped(userInfo: payload, server: otherServer))
        XCTAssertEqual(coordinator.notificationTapped(userInfo: payload, server: server), "/jobs/13")
        XCTAssertEqual(
            coordinator.notificationTapped(userInfo: ["syrus": ["target_path": "/legacy"]], server: otherServer),
            "/legacy"
        )
        XCTAssertEqual(
            PushCoordinator.openedNotification(from: payload),
            .init(notificationID: 13, serverID: serverID)
        )
    }

    func testReconciliationCorrectsBadgeRemovesStaleAlertsAndMarksOpenedNotification() async {
        let manager = FakeDeliveredNotificationManager()
        let serverID = PushRegistrationService.serverIdentifier(for: server)
        manager.delivered = [
            DeliveredNotification(requestIdentifier: "current", userInfo: ["syrus": ["server_id": serverID, "notification_id": 12]])!,
            DeliveredNotification(requestIdentifier: "stale", userInfo: ["syrus": ["server_id": serverID, "notification_id": 13]])!,
        ]
        let performer = FakePerformer()
        performer.statuses = [200]
        performer.bodies = [#"{"unread_count":4,"actionable_notification_ids":[12]}"#]

        await NotificationReconciler(manager: manager).reconcile(server: server, openedNotificationIDs: [13], via: performer)

        XCTAssertEqual(performer.requests.first?.path, NotificationReconciler.path)
        XCTAssertEqual(performer.requests.first?.body["delivered_notification_ids"] as? [Int], [13, 12])
        XCTAssertEqual(performer.requests.first?.body["opened_notification_ids"] as? [Int], [13])
        XCTAssertEqual(performer.requests.first?.body["opened_notification_id"] as? Int, 13)
        XCTAssertEqual(manager.removed, ["stale"])
        XCTAssertEqual(manager.badgeCounts, [4])
    }

    func testReconciliationIsIsolatedToSelectedServerAndSurvivesOffline() async throws {
        let manager = FakeDeliveredNotificationManager()
        let selectedID = PushRegistrationService.serverIdentifier(for: server)
        manager.delivered = [
            DeliveredNotification(requestIdentifier: "selected", userInfo: ["syrus": ["server_id": selectedID, "notification_id": 1]])!,
            DeliveredNotification(requestIdentifier: "other", userInfo: ["syrus": ["server_id": "other", "notification_id": 2]])!,
        ]
        let performer = FakePerformer()
        performer.statuses = [nil, 200]
        performer.bodies = ["", #"{"unread_count":1,"actionable_notification_ids":[1]}"#]

        await NotificationReconciler(manager: manager).reconcile(server: server, via: performer)

        XCTAssertEqual(performer.requests.first?.body["delivered_notification_ids"] as? [Int], [1])
        XCTAssertTrue(manager.removed.isEmpty)
        XCTAssertTrue(manager.badgeCounts.isEmpty)

        // A later foreground/page-activity pass recovers once the authenticated
        // web request becomes available, without ever touching another server.
        await NotificationReconciler(manager: manager).reconcile(server: server, via: performer)
        XCTAssertEqual(manager.badgeCounts, [1])
        XCTAssertFalse(manager.removed.contains("other"))
    }

    func testOpenedNotificationQueuedDuringForegroundReconciliationIsRetried() async {
        let manager = FakeDeliveredNotificationManager()
        let serverID = PushRegistrationService.serverIdentifier(for: server)
        manager.delivered = [
            DeliveredNotification(requestIdentifier: "opened", userInfo: ["syrus": ["server_id": serverID, "notification_id": 13]])!,
        ]
        let performer = FakePerformer()
        performer.statuses = [200, 200]
        performer.bodies = [
            #"{"unread_count":1,"actionable_notification_ids":[13]}"#,
            #"{"unread_count":0,"actionable_notification_ids":[]}"#,
        ]
        let requestStarted = AsyncGate()
        let responseGate = AsyncGate()
        performer.requestStarted = requestStarted
        performer.responseGate = responseGate

        let defaults = UserDefaults(suiteName: #function)!
        defaults.removePersistentDomain(forName: #function)
        let servers = ServerStore(defaults: defaults)
        servers.select(server)
        let reconciler = NotificationReconciler(manager: manager)
        let push = PushCoordinator(defaults: defaults, reconciler: reconciler)
        let model = AppModel(servers: servers, web: WebViewModel(monitorsNetwork: false), push: push)

        let foreground = Task { await model.reconcileNotifications(via: performer) }
        await requestStarted.wait()
        await model.reconcileNotifications(
            openedNotification: .init(notificationID: 13, serverID: serverID),
            via: performer
        )
        responseGate.open()
        await foreground.value

        XCTAssertEqual(performer.requests.count, 2)
        XCTAssertNil(performer.requests[0].body["opened_notification_id"])
        XCTAssertEqual(performer.requests[1].body["opened_notification_ids"] as? [Int], [13])
        XCTAssertEqual(performer.requests[1].body["opened_notification_id"] as? Int, 13)
    }

    func testServerSwitchDiscardsStaleBadgeAndReconcilesSelectedServer() async throws {
        let otherServer = try ServerURL.parse("https://other.example.com")
        let manager = FakeDeliveredNotificationManager()
        manager.delivered = [
            DeliveredNotification(requestIdentifier: "old", userInfo: ["syrus": [
                "server_id": PushRegistrationService.serverIdentifier(for: server),
                "notification_id": 1,
            ]])!,
            DeliveredNotification(requestIdentifier: "selected", userInfo: ["syrus": [
                "server_id": PushRegistrationService.serverIdentifier(for: otherServer),
                "notification_id": 2,
            ]])!,
        ]
        let performer = FakePerformer()
        performer.statuses = [200, 200]
        performer.bodies = [
            #"{"unread_count":7,"actionable_notification_ids":[1]}"#,
            #"{"unread_count":2,"actionable_notification_ids":[2]}"#,
        ]
        let requestStarted = AsyncGate()
        let responseGate = AsyncGate()
        performer.requestStarted = requestStarted
        performer.responseGate = responseGate

        let defaults = UserDefaults(suiteName: #function)!
        defaults.removePersistentDomain(forName: #function)
        let servers = ServerStore(defaults: defaults)
        servers.select(server)
        let reconciler = NotificationReconciler(manager: manager)
        let push = PushCoordinator(defaults: defaults, reconciler: reconciler)
        let model = AppModel(servers: servers, web: WebViewModel(monitorsNetwork: false), push: push)

        let oldServerReconciliation = Task { await model.reconcileNotifications(via: performer) }
        await requestStarted.wait()
        servers.select(otherServer)
        await model.reconcileNotifications(via: performer)
        responseGate.open()
        await oldServerReconciliation.value

        XCTAssertEqual(performer.requests.count, 2)
        XCTAssertEqual(performer.requests[0].body["delivered_notification_ids"] as? [Int], [1])
        XCTAssertEqual(performer.requests[1].body["delivered_notification_ids"] as? [Int], [2])
        XCTAssertEqual(manager.badgeCounts, [2])
    }

    func testOpenedNotificationIsReconciledOnlyWithItsOriginServer() async throws {
        let otherServer = try ServerURL.parse("https://other.example.com")
        let originServerID = PushRegistrationService.serverIdentifier(for: server)
        let selectedServerID = PushRegistrationService.serverIdentifier(for: otherServer)
        let manager = FakeDeliveredNotificationManager()
        manager.delivered = [
            DeliveredNotification(requestIdentifier: "origin", userInfo: ["syrus": [
                "server_id": originServerID,
                "notification_id": 13,
            ]])!,
            DeliveredNotification(requestIdentifier: "selected", userInfo: ["syrus": [
                "server_id": selectedServerID,
                "notification_id": 13,
            ]])!,
        ]
        let performer = FakePerformer()
        performer.statuses = [200, 200]
        performer.bodies = [
            #"{"unread_count":1,"actionable_notification_ids":[13]}"#,
            #"{"unread_count":0,"actionable_notification_ids":[]}"#,
        ]
        let defaults = UserDefaults(suiteName: #function)!
        defaults.removePersistentDomain(forName: #function)
        let servers = ServerStore(defaults: defaults)
        servers.select(otherServer)
        let model = AppModel(
            servers: servers,
            web: WebViewModel(monitorsNetwork: false),
            push: PushCoordinator(defaults: defaults, reconciler: NotificationReconciler(manager: manager))
        )

        await model.reconcileNotifications(
            openedNotification: .init(notificationID: 13, serverID: originServerID),
            via: performer
        )
        servers.select(server)
        await model.reconcileNotifications(via: performer)

        XCTAssertNil(performer.requests[0].body["opened_notification_id"])
        XCTAssertEqual(performer.requests[1].body["opened_notification_ids"] as? [Int], [13])
        XCTAssertEqual(performer.requests[1].body["opened_notification_id"] as? Int, 13)
        XCTAssertEqual(performer.requests.map { $0.body["delivered_notification_ids"] as? [Int] }, [[13], [13]])
    }

    func testMultipleOpenedNotificationsSurviveOfflineRecovery() async {
        let manager = FakeDeliveredNotificationManager()
        let serverID = PushRegistrationService.serverIdentifier(for: server)
        manager.delivered = [
            DeliveredNotification(requestIdentifier: "first", userInfo: ["syrus": ["server_id": serverID, "notification_id": 13]])!,
            DeliveredNotification(requestIdentifier: "second", userInfo: ["syrus": ["server_id": serverID, "notification_id": 14]])!,
        ]
        let performer = FakePerformer()
        performer.statuses = [nil, nil, 200]
        performer.bodies = ["", "", #"{"unread_count":0,"actionable_notification_ids":[],"acknowledged_opened_notification_ids":[13,14]}"#]
        let defaults = UserDefaults(suiteName: #function)!
        defaults.removePersistentDomain(forName: #function)
        let servers = ServerStore(defaults: defaults)
        servers.select(server)
        let model = AppModel(
            servers: servers,
            web: WebViewModel(monitorsNetwork: false),
            push: PushCoordinator(defaults: defaults, reconciler: NotificationReconciler(manager: manager))
        )

        await model.reconcileNotifications(
            openedNotification: .init(notificationID: 13, serverID: serverID),
            via: performer
        )
        await model.reconcileNotifications(
            openedNotification: .init(notificationID: 14, serverID: serverID),
            via: performer
        )
        await model.reconcileNotifications(via: performer)

        XCTAssertEqual(performer.requests[0].body["opened_notification_ids"] as? [Int], [13])
        XCTAssertEqual(performer.requests[1].body["opened_notification_ids"] as? [Int], [13, 14])
        XCTAssertEqual(performer.requests[2].body["opened_notification_ids"] as? [Int], [13, 14])
    }

    func testLegacyServerAcknowledgesOnlyScalarOpenedNotification() async {
        let manager = FakeDeliveredNotificationManager()
        let serverID = PushRegistrationService.serverIdentifier(for: server)
        manager.delivered = [
            DeliveredNotification(requestIdentifier: "first", userInfo: ["syrus": ["server_id": serverID, "notification_id": 13]])!,
            DeliveredNotification(requestIdentifier: "second", userInfo: ["syrus": ["server_id": serverID, "notification_id": 14]])!,
        ]
        let performer = FakePerformer()
        performer.statuses = [nil, nil, 200, 200]
        performer.bodies = [
            "",
            "",
            #"{"unread_count":1,"actionable_notification_ids":[13,14]}"#,
            #"{"unread_count":0,"actionable_notification_ids":[],"acknowledged_opened_notification_ids":[14]}"#,
        ]
        let defaults = UserDefaults(suiteName: #function)!
        defaults.removePersistentDomain(forName: #function)
        let servers = ServerStore(defaults: defaults)
        servers.select(server)
        let model = AppModel(
            servers: servers,
            web: WebViewModel(monitorsNetwork: false),
            push: PushCoordinator(defaults: defaults, reconciler: NotificationReconciler(manager: manager))
        )

        await model.reconcileNotifications(
            openedNotification: .init(notificationID: 13, serverID: serverID),
            via: performer
        )
        await model.reconcileNotifications(
            openedNotification: .init(notificationID: 14, serverID: serverID),
            via: performer
        )
        await model.reconcileNotifications(via: performer)
        await model.reconcileNotifications(via: performer)

        XCTAssertEqual(performer.requests[2].body["opened_notification_ids"] as? [Int], [13, 14])
        XCTAssertEqual(performer.requests[2].body["opened_notification_id"] as? Int, 13)
        XCTAssertEqual(performer.requests[3].body["opened_notification_ids"] as? [Int], [14])
    }

    // MARK: Diagnostics

    func testSyncOutcomesDistinguishFailureStates() async {
        let service = makeService()
        let performer = FakePerformer()
        performer.statuses = [nil, 401, 500, 201]
        var seen: [PushRegistrationService.SyncOutcome] = []
        for _ in 0..<4 {
            _ = await service.syncIfNeeded(server: server, via: performer)
            seen.append(service.lastSync)
        }
        XCTAssertEqual(seen, [.pageNotReady, .signedOut(401), .failed(500), .synced])
        let tokenless = makeService(token: nil)
        _ = await tokenless.syncIfNeeded(server: server, via: performer)
        XCTAssertEqual(tokenless.lastSync, .noToken)
    }

    func testLogoutInvalidationUnregistersAndForcesReRegistration() async {
        let service = makeService()
        let performer = FakePerformer()
        _ = await service.syncIfNeeded(server: server, via: performer)
        await service.unregister(via: performer)
        XCTAssertEqual(service.lastSync, .notAttempted)
        _ = await service.syncIfNeeded(server: server, via: performer)
        XCTAssertEqual(performer.requests.map(\.method), ["POST", "DELETE", "POST"])
    }

    func testServerSwitchRegistersAgainstNewServerOnly() async throws {
        let service = makeService()
        let performer = FakePerformer()
        let other = try ServerURL.parse("other.example.com")
        _ = await service.syncIfNeeded(server: server, via: performer)
        await service.unregister(via: performer)
        _ = await service.syncIfNeeded(server: other, via: performer)
        XCTAssertEqual(performer.requests.map(\.method), ["POST", "DELETE", "POST"])
        XCTAssertEqual(service.lastSync, .synced)
    }

    func testTokenIsRedacted() {
        let token = String(repeating: "ab", count: 32)
        let redacted = DeviceToken.redacted(token)
        XCTAssertFalse(redacted.contains(token))
        XCTAssertEqual(redacted, "…ababab (64 chars)")
        XCTAssertEqual(DeviceToken.redacted(nil), "—")
    }

    func testProbeParsesDevicesAndStates() async {
        let service = makeService(token: "00112233aabbcc")
        let performer = FakePerformer()
        performer.statuses = [200, 401, nil, 500]
        performer.bodies = [
            #"{"apns_configured":true,"mobile_devices":[{"id":4,"apns_environment":"sandbox","token_suffix":"aabbcc","disabled_at":null,"disabled_reason":null}]}"#,
        ]
        let signedIn = await service.probeServer(via: performer)
        guard case .signedIn(let state) = signedIn else { return XCTFail("expected signed in, got \(signedIn)") }
        XCTAssertTrue(state.apnsConfigured)
        XCTAssertEqual(state.device(matching: "00112233aabbcc")?.id, 4)
        XCTAssertNil(state.device(matching: "ffffff"))
        XCTAssertEqual(performer.requests.first?.method, "GET")

        let signedOut = await service.probeServer(via: performer)
        let notReady = await service.probeServer(via: performer)
        let failed = await service.probeServer(via: performer)
        XCTAssertEqual(signedOut, .signedOut)
        XCTAssertEqual(notReady, .pageNotReady)
        XCTAssertEqual(failed, .failed(500))
    }

    func testTestNotificationOutcomes() async {
        let service = makeService(token: "abcd")
        let performer = FakePerformer()
        performer.statuses = [200, 200, 200, 503, 422, 401, nil, 500]
        performer.bodies = [
            #"{"delivered":1,"target_path":"/notifications","results":[]}"#,
            #"{"delivered":0,"results":[{"outcome":"token_rejected","reason":"BadDeviceToken"}]}"#,
            #"{"delivered":0,"results":[{"outcome":"failed","reason":"TooManyRequests"}]}"#,
            #"{"error":{"code":"apns_not_configured"}}"#,
            #"{"error":{"code":"no_registered_device"}}"#,
            "", "", "",
        ]
        var outcomes: [TestPushOutcome] = []
        for _ in 0..<8 { outcomes.append(await service.sendTestNotification(via: performer)) }

        XCTAssertEqual(outcomes, [
            .sent(deepLink: "/notifications"),
            .tokenRejected("BadDeviceToken"),
            .failed("TooManyRequests"),
            .apnsNotConfigured,
            .noRegisteredDevice,
            .signedOut,
            .pageNotReady,
            .failed("HTTP 500"),
        ])
        XCTAssertEqual(performer.requests[0].path, "/api/v1/app/mobile_devices/test_notification")
        XCTAssertEqual(performer.requests[0].body["token"] as? String, "abcd")
    }

    func testRouteOutcomesAndEventLog() {
        func payload(_ path: Any?, kind: String? = nil) -> [AnyHashable: Any] {
            var syrus: [String: Any] = [:]
            if let path { syrus["target_path"] = path }
            if let kind { syrus["kind"] = kind }
            return ["syrus": syrus]
        }
        XCTAssertEqual(NotificationRoute.outcome(from: payload("/notifications", kind: "test")), .path("/notifications"))
        XCTAssertEqual(NotificationRoute.outcome(from: payload(nil)), .noTarget)
        XCTAssertEqual(NotificationRoute.outcome(from: ["aps": [:]]), .noTarget)
        XCTAssertEqual(NotificationRoute.outcome(from: payload("//evil.example.com")), .rejected("//evil.example.com"))
        XCTAssertEqual(NotificationRoute.kind(from: payload("/x", kind: "test")), "test")

        var log = PushEventLog()
        log.pushReceived(userInfo: payload("/notifications", kind: "test"), foreground: false)
        log.deepLink(.path("/notifications"))
        XCTAssertEqual(log.lastPush?.summary, "test (tapped)")
        XCTAssertEqual(log.lastDeepLink?.summary, "opened /notifications")
        log.deepLink(.rejected("https://evil.example.com"))
        XCTAssertTrue(log.lastDeepLink?.summary.hasPrefix("rejected") == true)
        log.registrationFailed("no entitlement")
        XCTAssertEqual(log.registrationError?.summary, "no entitlement")
        log.registrationSucceeded()
        XCTAssertNil(log.registrationError)
    }

    private func input(
        token: String? = "00112233aabbcc",
        auth: UNAuthorizationStatus = .authorized,
        sync: PushRegistrationService.SyncOutcome = .synced,
        probe: ServerProbe = .notChecked
    ) -> DiagnosticsInput {
        DiagnosticsInput(
            server: server, authorization: auth, token: token, apnsEnvironment: "sandbox", bundleID: "app.syrus.ios",
            appVersion: "0.1.0", buildNumber: "7", sync: sync, probe: probe, events: PushEventLog()
        )
    }

    private func row(_ title: String, _ input: DiagnosticsInput) -> DiagnosticsRow {
        DiagnosticsReport.rows(for: input).first { $0.title == title }!
    }

    func testReportNeverShowsFullTokenOrSecrets() {
        let rows = DiagnosticsReport.rows(for: input())
        XCTAssertFalse(rows.contains { $0.value.contains("00112233aabbcc") })
        XCTAssertEqual(row("APNs token", input()).value, "…aabbcc (14 chars)")
        XCTAssertEqual(row("App version", input()).value, "0.1.0 (7)")
    }

    func testReportFlagsEachFailureStep() {
        XCTAssertEqual(row("Notification permission", input(auth: .denied)).status, .problem)
        XCTAssertEqual(row("APNs token", input(token: nil)).status, .problem)
        XCTAssertEqual(row("Token sync", input(sync: .signedOut(401))).status, .problem)
        XCTAssertEqual(row("Session", input(probe: .signedOut)).status, .problem)
        XCTAssertEqual(row("Session", input(probe: .pageNotReady)).status, .warning)

        func serverRow(_ state: ServerPushState) -> DiagnosticsRow {
            row("Server push status", input(probe: .signedIn(state)))
        }
        func device(env: String = "sandbox", reason: String? = nil, active: Bool = true) -> ServerPushState.Device {
            .init(id: 1, environment: env, tokenSuffix: "aabbcc", disabledReason: reason, isActive: active, lastDeliveredAt: nil)
        }
        XCTAssertEqual(serverRow(.init(apnsConfigured: false, devices: [device()])).value, "APNs is not configured on this server")
        XCTAssertEqual(serverRow(.init(apnsConfigured: true, devices: [])).value, "This device is not registered")
        XCTAssertEqual(serverRow(.init(apnsConfigured: true, devices: [device(reason: "BadDeviceToken", active: false)])).value, "Disabled by server: BadDeviceToken")
        XCTAssertTrue(serverRow(.init(apnsConfigured: true, devices: [device(env: "production")])).value.hasPrefix("Environment mismatch"))
        XCTAssertEqual(serverRow(.init(apnsConfigured: true, devices: [device()])).status, .ok)
    }

    func testRefreshDiagnosticsProbesAfterRegistrationForStaleDevice() async {
        let coordinator = PushCoordinator(defaults: UserDefaults(suiteName: "push-refresh-test")!)
        coordinator.service.update(token: "00112233aabbcc")
        let performer = FakePerformer()
        performer.statuses = [201, 200]
        performer.bodies = [
            "",
            #"{"apns_configured":true,"mobile_devices":[{"id":4,"apns_environment":"sandbox","token_suffix":"aabbcc","disabled_at":null,"disabled_reason":null}]}"#,
        ]
        await coordinator.refreshDiagnostics(server: server, via: performer)
        XCTAssertEqual(performer.requests.map(\.method), ["POST", "GET"])
        guard case .signedIn(let state) = coordinator.probe else { return XCTFail("expected signed in") }
        XCTAssertEqual(state.device(matching: "00112233aabbcc")?.id, 4)
        XCTAssertTrue(state.device(matching: "00112233aabbcc")?.isActive ?? false)
    }
}
