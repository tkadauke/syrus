require "ios/prepare_detector"
require "ios/swiftpm_grader_type"
require "ios/xcodebuild_grader_type"
require "ios/beta_deploy_type"
require "ios/beta_destination/zealot"
require "ios/beta_destination/testflight"
require "ios/ecosystem"
require "ios/idb_capability_probe"
require "ios/simulator/idb_simctl_driver"
require "ios/simulator/relay_handler"
require "ios/project_detector"

module Ios
  extend Syrus::Host::PluginApi

  syrus_plugin "ios" do
    default_enabled true

    disableable true
    experimental false
    requires_syrus nil
    description "iOS/Xcode support: typed xcodebuild and SwiftPM graders, a typed deploy that ships iOS and macOS builds to TestFlight or ad-hoc iOS builds to Zealot, and an iOS Simulator runtime session provider"
    long_description "iOS provides typed grader declarations for common macOS worker validation patterns: xcodebuild simulator tests with explicit schemes, destinations, DerivedData and xcresult bundles, plus Swift Package Manager build/test commands. It declares normal execution capabilities instead of adding platform-specific scheduler branches.\n\nUse it for iOS and Swift projects that run on native macOS workers with Xcode installed. Coding-mode iOS editor support is intentionally out of scope."
    homepage "https://github.com/tkadauke/syrus"
    icon_url "/plugin-icons/ios.svg"
    author "Thomas Kadauke"
    category "language"
    optionally_depends_on [ "build_cache" ]
    prepare_priority 48

    suggests_enabling "iOS repositories get typed xcodebuild and SwiftPM graders with macOS/Xcode capability metadata and isolated build artifacts." do |signals|
      signals.repositories_detecting("ios")
    end

    provides ecosystem: "Ios::Ecosystem", implements: %i[detect_prepare]
    provides ecosystem: "Ios::XcodebuildEcosystem", key: :xcodebuild, implements: %i[grader_types]
    provides ecosystem: "Ios::SwiftpmEcosystem", key: :swiftpm, implements: %i[grader_types]
    provides ecosystem: "Ios::IosBetaEcosystem", key: :ios_beta, provisional: %i[deploy_types]
    provides ecosystem: "Ios::ZealotEcosystem", key: :zealot_ios, provisional: %i[deploy_types]

    runtime_session runtime_session_provider: "Ios::RuntimeSessionProvider"

    # The daemon-side half of the provider: a relay daemon on a Mac worker
    # routes `ios_simulator` RPCs here. Registering is idempotent and the
    # handler is a process-wide singleton, so reloads keep its log buffers.
    on_boot do
      Syrus::Host::RuntimeRelayHandlers.register(Ios::Simulator::RelayHandler::HANDLER_KEY, Ios::Simulator::RelayHandler.shared)
    end

    worker_capability_probe dimension: "toolchain", token: "idb", probe: "Ios::IdbCapabilityProbe"
    worker_capability_probe dimension: "toolchain", token: "idb_companion", probe: "Ios::IdbCompanionCapabilityProbe"

    config_schema [
      { key: "zealot_base_url", label: "Zealot base URL", type: :string, required: false,
        description: "Base URL of the Zealot instance that receives `type: ios_beta` deploys with `destination: zealot`, e.g. https://apps.example.com." },
      { key: "zealot_token_credential", label: "Zealot API token credential", type: :credential, required: false,
        description: "Name or id of the credential-store credential holding the Zealot API token." },
      { key: "asc_api_key_credential", label: "App Store Connect API key (.p8) credential", type: :credential, required: false,
        description: "Name or id of the credential-store file credential holding the App Store Connect API key (.p8)." },
      { key: "asc_key_id_credential", label: "App Store Connect key ID credential", type: :credential, required: false,
        description: "Name or id of the credential-store credential holding the API key ID." },
      { key: "asc_issuer_id_credential", label: "App Store Connect issuer ID credential", type: :credential, required: false,
        description: "Name or id of the credential-store credential holding the issuer ID." },
      { key: "apple_team_id", label: "Apple team ID", type: :string, required: false,
        description: "Development team ID used for signing (DEVELOPMENT_TEAM)." }
    ]
  end
end
