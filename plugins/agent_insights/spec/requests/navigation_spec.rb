require "rails_helper"
require Rails.root.join("spec/support/shared_examples/navigation_provider")

RSpec.describe "Agent Insights navigation", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(global_role: "user") }
  let(:repository) { Factories.repository(user:) }
  let(:provider_id) { "agent_insights.insights" }
  let(:owner_id) { provider_id }
  let(:query) { "cache" }
  let!(:suggestion) { insight(repository, "Cache misses") }
  let(:target_id) { "slug:INSIGHT:#{suggestion.id}" }
  let(:canonical_url) { "/s/INSIGHT-#{suggestion.id}" }

  prepend_before do
    PluginRecord.find_or_create_by!(name: "agent_insights").update!(enabled: true)
  end

  def insight(repo, title, **attrs)
    job = Factories.job(repository: repo, user: repo.user, kind: "agent_insight", issue_number: nil)
    AgentInsights::Suggestion.create!(job:, repository: repo, title:, category: "repeated_failure",
      severity: "medium", confidence: 0.5, **attrs)
  end

  def dispatch(**params)
    Navigation::Dispatch.new(Navigation::Catalog.new(user), params)
  end

  it_behaves_like "a saved navigation destination", "agent_insights"
  include_examples "a navigation provider"

  it "finds archived titles across accessible repositories and follows each repository's current order" do
    # Allow cold provider lookups on loaded workers while testing search results.
    stub_const("Navigation::Catalog::METADATA_BUDGET", 5.0)
    stub_const("Navigation::Catalog::PROVIDER_METADATA_LIMIT", 5.0)
    stub_const("Navigation::Dispatch::PROVIDER_BUDGET", 5.0)
    stub_const("Navigation::Dispatch::BUDGET", 10.0)
    sign_in_as(user)
    other = Factories.repository(user:)
    retired = insight(other, "Old cache", state: "retired", retired_reason: "Fixed")
    retired_id = "slug:INSIGHT:#{retired.id}"
    insight(Factories.repository(user: admin), "Secret cache")
    hits = dispatch(repositoryId: other.id).search(provider_id, query).fetch(:targets)
    expect(hits).to contain_exactly(
      include(id: target_id, category: "all", title: suggestion.title, slug: "INSIGHT-#{suggestion.id}",
        repositoryId: repository.id, breadcrumbs: [ repository.slug, "Insights" ], matchKind: "prefix"),
      include(id: retired_id, repositoryId: other.id, matchKind: "fuzzy")
    )
    get canonical_url
    expect(response).to redirect_to("/repositories/#{repository.id}/plugin/insights?state=all&page=1#INSIGHT-#{suggestion.id}")

    20.times { suggestion.dup.update!(severity: "high", title: "Earlier") }
    resolved = dispatch.resolve([ target_id, retired_id ]).fetch(:targets)
    expect(resolved).to match([ include(subtitle: "Page 2"), include(subtitle: "Page 1") ])
    get resolved.first.fetch(:url)
    expect(response).to redirect_to("/repositories/#{repository.id}/plugin/insights?state=all&page=2#INSIGHT-#{suggestion.id}")
    get resolved.last.fetch(:url)
    expect(response).to redirect_to("/repositories/#{other.id}/plugin/insights?state=all&page=1#INSIGHT-#{retired.id}")
    expect(suggestion.reload).to be_pending
    expect(retired.reload).to be_retired
  end

  it "limits literal title matches, preferring exact matches and respecting category" do
    exact = insight(repository, "CACHE")
    expect(dispatch(limit: 1).search(provider_id, query)[:targets]).to contain_exactly(
      include(id: "slug:INSIGHT:#{exact.id}", matchKind: "exact")
    )
    expect(dispatch(category: "jobs").search(provider_id, query)[:targets]).to be_empty
    expect(dispatch.search(provider_id, "  ")[:targets]).to be_empty
    suggestion.update!(title: "Cache 10%_full", suggested_prompt: "Only in prompt")
    expect(dispatch.search(provider_id, "%_")[:targets]).to contain_exactly(include(id: target_id))
    expect(dispatch.search(provider_id, "prompt")[:targets]).to be_empty
  end

  it "keeps the same visible match at limit one when a masked credential also matches" do
    visible = insight(Factories.repository(user:), "Check titlesecret")
    %w[unrelated titlesecret].each do |secret|
      suggestion.update!(title: "Cache https://x-access-token:ghs_#{secret}@github.com/acme/widgets.git")
      expect(dispatch(limit: 1).search(provider_id, "titlesecret")[:targets]).to contain_exactly(
        include(id: "slug:INSIGHT:#{visible.id}", matchKind: "fuzzy")
      )
    end
  end

  it "uses localized parents and hides credentials from both discovery and saved targets" do
    suggestion.update!(title: "Cache https://x-access-token:ghs_titlesecret@github.com/acme/widgets.git")
    expect(dispatch.search(provider_id, "titlesecret")[:targets]).to be_empty
    I18n.with_locale(:de) do
      target = dispatch.resolve([ target_id ])[:targets].fetch(0)
      expect(target).to include(breadcrumbs: [ repository.slug, "Einblicke" ], subtitle: "Seite 1")
      expect(target.fetch(:title)).not_to include("titlesecret")
    end
  end

  it "batches page and parent lookups across repositories" do
    ids = [ target_id ] + Array.new(4) do
      record = insight(Factories.repository(user:), "Cache refresh")
      "slug:INSIGHT:#{record.id}"
    end
    reads = lambda do |batch|
      service = dispatch
      count = 0
      capture = ->(*, payload) { count += 1 if payload[:sql].match?(/\ASELECT/i) && !payload[:cached] }
      result = ActiveSupport::Notifications.subscribed(capture, "sql.active_record") { service.resolve(batch) }
      expect(result[:targets].pluck(:id)).to eq(batch)
      count
    end
    AgentInsights::Suggestion.uncached do
      single = reads.call([ target_id ])
      expect(reads.call(ids)).to be <= single
    end
  end

  it "checks both invocation scope and live membership even with a previously authorized catalog" do
    service = dispatch
    expect(service.resolve([ target_id ])[:targets]).to contain_exactly(include(id: target_id))
    context = Navigation::Dispatch::Context.new(user:, repository_ids: [], repository_id: nil,
      page: nil, category: "all", limit: 10, deadline: Float::INFINITY, report_failure: -> { })
    expect(AgentInsights::NavigationProvider.search(query, context)).to be_empty
    expect(AgentInsights::NavigationProvider.resolve([ target_id ], context)).to be_empty

    RepositoryMembership.create!(repository:, user: admin, role: "admin")
    repository.membership_for(user).destroy_preserving_admin!
    expect(service.search(provider_id, query)[:targets]).to be_empty
    expect(service.resolve([ target_id ])[:targets]).to be_empty
    sign_in_as(user)
    get canonical_url
    expect(response).to have_http_status(:not_found)
  end

  it "drops malformed and deleted identities without losing valid results" do
    expect(dispatch.resolve([ "#{target_id}x", "slug:INSIGHT:0#{suggestion.id}", target_id ])[:targets])
      .to contain_exactly(include(id: target_id))
    suggestion.destroy!
    expect(dispatch.resolve([ target_id ])).to include(targets: [], failed: false)
  end

  it "withdraws discovery and saved identities when disabled or unloaded" do
    expect(dispatch.resolve([ target_id ])[:targets]).to contain_exactly(include(id: target_id))
    plugin = PluginRecord.find_by!(name: "agent_insights")
    plugin.update!(enabled: false)
    expect(dispatch.search(provider_id, query)[:targets]).to be_empty
    expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
    plugin.update!(enabled: true)
    expect(dispatch.resolve([ target_id ])[:targets]).to contain_exactly(include(id: target_id))
    Syrus::PluginRegistry.reset!
    expect(dispatch.search(provider_id, query)[:targets]).to be_empty
    expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
  end
end
