import XCTest
@testable import Syrus

final class ReleaseMetadataTests: XCTestCase {
    private var bundle: Bundle { Bundle(for: AppDelegate.self) }

    func testPrivacyManifestIsBundledAndDeclaresNoTracking() throws {
        let url = try XCTUnwrap(bundle.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let plist = try XCTUnwrap(NSDictionary(contentsOf: url))
        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        let types = try XCTUnwrap(plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        XCTAssertTrue(types.contains { $0["NSPrivacyCollectedDataType"] as? String == "NSPrivacyCollectedDataTypeAudioData" })
    }

    func testScreencastUsageDescriptionsAreBundled() {
        XCTAssertNotNil(bundle.object(forInfoDictionaryKey: "NSScreenCaptureUsageDescription") as? String)
        XCTAssertNotNil(bundle.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String)
    }

    func testExportComplianceDeclared() {
        XCTAssertEqual(bundle.object(forInfoDictionaryKey: "ITSAppUsesNonExemptEncryption") as? Bool, false)
    }

    /// Reads the committed default from the xcconfig source rather than the
    /// running bundle, so a local PRODUCT_BUNDLE_IDENTIFIER override in the
    /// git-ignored Local.xcconfig does not break simulator tests.
    func testBundleIdentifierDefaultsFromConfig() throws {
        let tests = URL(fileURLWithPath: #filePath)
        let shared = tests.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Config/Shared.xcconfig")
        let text = try String(contentsOf: shared, encoding: .utf8)
        XCTAssertTrue(text.contains("SYRUS_IOS_BUNDLE_ID = app.syrus.ios"))
        XCTAssertTrue(text.contains("PRODUCT_BUNDLE_IDENTIFIER = $(SYRUS_IOS_BUNDLE_ID)"))
        XCTAssertNotNil(bundle.bundleIdentifier)
    }

    func testAppIntentMetadataContainsTheReadOnlyEntryPoints() throws {
        let metadata = try XCTUnwrap(bundle.resourceURL?.appendingPathComponent("Metadata.appintents/extract.actionsdata"))
        let data = try Data(contentsOf: metadata)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let actions = try XCTUnwrap(payload["actions"] as? [String: [String: Any]])
        let expected = [
            "OpenApprovalsIntent",
            "OpenRunningJobsIntent",
            "OpenRepositoryHealthIntent",
            "OpenJobIntent",
            "OpenNewChatIntent",
        ]

        XCTAssertEqual(Set(actions.keys), Set(expected))
        for name in expected { XCTAssertEqual(actions[name]?["openAppWhenRun"] as? Bool, true, name) }
    }

    func testShortcutPhrasesAreBundledForEverySupportedLocalization() {
        for localization in ["de", "la"] {
            XCTAssertNotNil(
                bundle.path(forResource: "AppShortcuts", ofType: "strings", inDirectory: nil, forLocalization: localization),
                localization
            )
        }
    }
}
