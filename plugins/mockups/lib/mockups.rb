require "mockups/data_cleanup"

module Mockups
  extend Syrus::Host::PluginApi

  INVARIANT_PACK_ROOT = File.expand_path("../config/invariant_packs", __dir__).freeze

  syrus_plugin "mockups" do
    provides "data_invariants:rule_pack" => "Mockups"
    experimental false
    requires_syrus nil
    display_name "Mockups"
    description "Scratch-directory-scoped write/edit tools plus show_preview/close_preview " \
      "so planning-mode chat agents can build and show an HTML/CSS/JS mockup " \
      "or interactive widget without ever touching the attached repository checkout."
    long_description "Mockups gives planning-mode chat agents a safe scratch area for building lightweight HTML, CSS, and JavaScript sketches. The tools are scoped away from repository checkouts, so agents can mock up ideas and show interactive artifacts without modifying project code.\n\nUse this plugin when chat should support exploratory UI sketches before a real job is filed. It is deliberately not the repository preview feature: those run actual application code from a workflow workspace, and this never touches the checkout."
    homepage "https://github.com/tkadauke/syrus"
    icon_url "/plugin-icons/mockups.svg"
    author "Thomas Kadauke"
    category "agent_capability"
    default_enabled true
    disableable true
    # Optional: render_preview needs the Browser plugin's Playwright session and
    # answers an actionable error without it; every other tool is unaffected.
    optionally_depends_on [ "browser" ]
    data_policy preview_panel_retentions: "Mockups::PreviewPanelRetention"
    provides sidebar_pages: "Mockups::SidebarPages"
    provides navigation_provider: "Mockups::NavigationProvider"
    provides action_provider: "Mockups::PreviewActions"
    chat_integration media_sources: "Mockups::MediaSource",
                     payload_contributors: "Mockups::PayloadContributor",
                     prompt_injectors: "Mockups::PromptSection"
    toolkit chat_tools: "Mockups::ChatToolSet"
    surface filter_subjects: { mockup: { model: "Mockups::Mockup", chips: "Mockups::FilterSubject::CHIPS" } }

    # Mockups index core panels, so an entry outlives the plugin being disabled
    # but not the panel or chat it points at.
    always do |scope|
      Mockups::DataCleanup.install_into(scope)
    end

    route :patch, "/api/v1/app/mockups/panels/:id/rename", to: "api/v1/app/mockups#rename"
    route :patch, "/api/v1/app/mockups/panels/:id/close", to: "api/v1/app/mockups#close"
    route :get, "/api/v1/app/mockups", to: "api/v1/app/mockups#index"
    route :get, "/api/v1/app/mockups/:id", to: "api/v1/app/mockups#show"

    frontend routes: { "mockups/MockupsPage" => "app/frontend/routes/MockupsPage.tsx" },
             i18n: [ "app/frontend/i18n/locales/*/mockups.json" ]
  end
end
