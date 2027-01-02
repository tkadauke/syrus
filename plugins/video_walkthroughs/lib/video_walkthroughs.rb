module VideoWalkthroughs
  extend Syrus::Host::PluginApi

  INVARIANT_PACK_ROOT = File.expand_path("../config/invariant_packs", __dir__).freeze

  syrus_plugin "video_walkthroughs" do
    provides "data_invariants:rule_pack" => "VideoWalkthroughs"
    requires_syrus nil
    experimental true
    display_name "Walkthrough Videos"
    description "Record or drag a narrated screen recording into a chat; Gemini analyzes it " \
      "and the chat agent works it toward an Epic."
    long_description "Walkthrough Videos turns a narrated screen recording into work. Drop a video into a chat and Gemini produces a timestamped transcript, topical sections, and grounded issue reports; the chat agent then pulls that report and crisp stills with its own tools and drives toward an Epic through the normal proposal machinery.\n\nGemini is the eyes and the chat agent stays the brain: every step is a real tool call you can trace. Requires a Gemini AI Studio API key per user. Stored videos are pruned on a retention window and an instance-wide storage budget; the analysis and screenshots always persist.\n\nThe desktop app's screen recorder and red-pen annotation overlay ship with the desktop app itself and stay available regardless of this plugin -- what this plugin owns is the intake, analysis, and chat handoff."
    homepage "https://github.com/tkadauke/syrus"
    icon_url "/plugin-icons/video_walkthroughs.svg"
    author "Stephan Kadauke"
    category "agent_capability"
    # Was a Labs feature flag defaulting off, and a plugin is its own feature
    # flag: the flag is gone and this is what replaced it.
    default_enabled false
    disableable true
    # Gemini uploads and polling run for minutes; they had their own low-
    # concurrency queue in core precisely so they could not pin default
    # threads, and the plugin keeps it.
    home_queue :videos
    optionally_depends_on [ "metrics_dashboard" ]

    lifecycle callback_providers: "VideoWalkthroughs::Callbacks"
    slug_type prefix: "WALKTHROUGH", display_label: "Walkthrough", resolver: "VideoWalkthroughs::SlugType"
    provides action_provider: "VideoWalkthroughs::RecordingActions"
    provides "metrics_dashboard:tab" => "VideoWalkthroughs::MetricsDashboardTabs"
    chat_integration payload_contributors: "VideoWalkthroughs::PayloadContributor",
                     turn_orientations: "VideoWalkthroughs::TurnOrientation"
    toolkit chat_tools: "VideoWalkthroughs::ChatToolSet",
            credential_probes: { "gemini_api_key" => "VideoWalkthroughs::CredentialProbe" }

    route :post, "/api/v1/app/chats/:chat_id/video_walkthroughs", to: "api/v1/app/video_walkthroughs#create"
    route :post, "/api/v1/app/video_walkthroughs/:id/retry", to: "api/v1/app/video_walkthroughs#retry"

    # Walkthroughs belong to a chat and a user, and deleting either has to take
    # them (and their blobs) with it whether the plugin is on or not -- a
    # disabled plugin must not leave orphaned 500MB blobs behind.
    always "chat session associations" do |_scope|
      unless Syrus::Host::ChatSessionRecord.reflect_on_association(:video_walkthroughs)
        Syrus::Host::ChatSessionRecord.has_many :video_walkthroughs,
                             class_name: "VideoWalkthroughs::Walkthrough",
                             foreign_key: :chat_session_id,
                             dependent: :destroy
      end
      nil
    end

    # A plain aggregate value on a timer -- the declarative sample-block form
    # (see Syrus::Host::PluginApi::Definition#metrics) samples this on the shared
    # control-plane tick, independent of Callbacks#on_tick's own daily
    # retention cadence.
    metrics do
      gauge :storage_bytes,
            comment: "Total bytes of stored video blobs, weighed against AppSetting.video_storage_budget_bytes " \
                     "before PruneJob's LRU eviction runs" do
        VideoWalkthroughs::Walkthrough.total_stored_bytes
      end
    end

    # Retention is enforced on the plugin's own tick rather than the host's
    # recurring.yml, so removing the plugin removes the schedule with it.
    tick_interval 1.day
  end
end
