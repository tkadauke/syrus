require "github_source/data_cleanup"

module SyrusGithubSource
  extend Syrus::Host::PluginApi

  INVARIANT_PACK_ROOT = File.expand_path("../config/invariant_packs", __dir__).freeze

  syrus_plugin "github_source" do
    provides "data_invariants:rule_pack" => "SyrusGithubSource"
    experimental false
    requires_syrus nil
    display_name "GitHub Source"
    description "Ingests GitHub issues and provides GitHub PR operations."
    long_description "GitHub Source is Syrus' built-in GitHub integration. It polls issues and pull requests, opens and updates PRs, reads check state, performs landing operations, and supplies the source-control primitives other workflows rely on.\n\nFor most Syrus installations this is the default path for issue-to-PR automation, so it is enabled out of the box. It can be disabled once nothing depends on it: the disable guard blocks the attempt while any input source or active repository still uses it. Future source plugins can follow the same extension points."
    homepage "https://github.com/tkadauke/syrus"
    icon_url "/plugin-icons/github_source.svg"
    author "Thomas Kadauke"
    category "input_source"
    default_enabled true
    disableable true
    provides action_provider: "GithubSource::Actions"
    provides repo_page_tabs: "GithubSource::RepoPageTabs",
             ui_slots: "GithubSource::UiSlots",
             admin_pages: "GithubSource::AdminPages"
    source_host input_source: "InputSources::Github",
                source_control_provider: "SourceControl::GithubOperations"
    workflow_kinds closure_reasons: [
      { reason: "external_pr_superseded", category: "bookkeeping", tracks_external_pr_terminal_state: true },
      { reason: "external_pr_stale", category: "bookkeeping" }
    ]
    route :get, "/api/v1/app/admin/github_api_usage", to: "api/v1/app/admin/github_api_usage#show"
    route :get, "/admin/github_api_usage", to: "spa#show"
    route :get, "/api/v1/app/repositories/:repository_id/issues", to: "api/v1/app/repository_issues#issues"
    route :post, "/api/v1/app/repositories/:repository_id/issues/close", to: "api/v1/app/repository_issues#close_issue"
    route :post, "/api/v1/app/repositories/:repository_id/issues/delegate", to: "api/v1/app/repository_issues#delegate_issue"
    route :post, "/api/v1/app/repositories/:repository_id/issues/review", to: "api/v1/app/repository_issues#review_issues"
    route :post, "/api/v1/app/repositories/:repository_id/issues/bulk", to: "api/v1/app/repository_issues#bulk_issues"
    frontend routes: {
          "github_source/RepositoryIssues" => "app/frontend/repo_tabs/RepositoryIssues.tsx",
          "github_source/AdminGithubApiUsage" => "app/frontend/routes/AdminGithubApiUsage.tsx"
        },
        ui_slots: { "github_source/UntaggedIssuesBanner" => "app/frontend/ui_slots/UntaggedIssuesBanner.tsx" },
        i18n: [ "app/frontend/i18n/locales/*/github_source.json" ]

    always do |scope|
      GithubSource::DataCleanup.install_into(scope)
    end
  end
end
