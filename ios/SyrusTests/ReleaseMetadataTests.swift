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
        XCTAssertTrue(text.contains("SYRUS_APP_BUNDLE_IDENTIFIER = $(SYRUS_IOS_BUNDLE_ID)"))
        XCTAssertTrue(text.contains("SYRUS_APP_GROUP_IDENTIFIER = group.$(SYRUS_APP_BUNDLE_IDENTIFIER)"))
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

    func testIntentMetadataAndShortcutPhrasesAreBundledForEverySupportedLocalization() throws {
        let intentKeys = [
            "Open Approvals",
            "Open your Syrus approval inbox without approving anything.",
            "Server",
            "Open Running Jobs",
            "Open the running Jobs view in Syrus.",
            "Open Repository Health",
            "Open Syrus repository health.",
            "Open Job",
            "Open a Syrus Job by its canonical ID.",
            "Job ID",
            "What is the canonical Job ID?",
            "Which Syrus server contains this Job?",
            "Open New Chat",
            "Open a new Syrus chat.",
            "Syrus Server",
            "Approvals",
            "Running Jobs",
            "Repository Health",
            "New Chat",
            "Search for “%@”",
            "Search for pull request %@",
        ]
        let phraseKeys = [
            "Open approvals in ${applicationName}",
            "Show my ${applicationName} approvals",
            "Open running Jobs in ${applicationName}",
            "Show running ${applicationName} Jobs",
            "Open repository health in ${applicationName}",
            "Show ${applicationName} repository health",
            "Open a Job in ${applicationName}",
            "Show a Job in ${applicationName}",
            "Start a new chat in ${applicationName}",
            "Open a new ${applicationName} chat",
        ]

        for localization in ["de", "la"] {
            let intents = try localizedStrings(named: "Localizable", localization: localization)
            let phrases = try localizedStrings(named: "AppShortcuts", localization: localization)

            for key in intentKeys { XCTAssertFalse(intents[key, default: ""].isEmpty, "\(localization): \(key)") }
            for key in phraseKeys { XCTAssertFalse(phrases[key, default: ""].isEmpty, "\(localization): \(key)") }
        }
    }

    private func localizedStrings(named name: String, localization: String) throws -> [String: String] {
        let path = try XCTUnwrap(
            bundle.path(forResource: name, ofType: "strings", inDirectory: nil, forLocalization: localization),
            localization
        )
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
    }
}
