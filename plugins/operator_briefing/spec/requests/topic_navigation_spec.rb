require "rails_helper"
require Rails.root.join("spec/support/shared_examples/navigation_provider")

RSpec.describe "Briefing topic navigation", type: :request do
  let(:user) { Factories.user(global_role: "admin") }
  let(:repository) { Factories.repository }
  let!(:membership) { RepositoryMembership.create!(user:, repository:, role: "read") }
  let!(:topic) { OperatorBriefing::BriefingTopic.create!(repository:, slug: "deploy", title: "Release notes") }
  let(:provider_id) { "operator_briefing.topics" }
  let(:owner_id) { provider_id }
  let(:query) { "lease" }
  let(:target_id) { "entity:operator_briefing.topic:#{topic.id}" }
  let(:canonical_url) { "/briefing/topics/#{topic.id}" }

  before do
    # A provider timing out only during bootstrap changes the scope before
    # resolution, masking the membership change these examples exercise.
    stub_const("Navigation::Catalog::METADATA_BUDGET", 30.0)
    stub_const("Navigation::Catalog::PROVIDER_METADATA_LIMIT", 5.0)
    stub_const("Navigation::Catalog::CORE_METADATA_LIMIT", 5.0)
    stub_const("Navigation::Dispatch::PROVIDER_BUDGET", 5.0)
    stub_const("Navigation::Dispatch::BUDGET", 10.0)
    # Shared examples run under the host spec path, outside plugin auto-enablement.
    PluginRecord.find_by!(name: "operator_briefing").update!(enabled: true)
    sign_in_as(user)
  end

  def dispatch(**params)
    Navigation::Dispatch.new(Navigation::Catalog.new(user), params)
  end

  it_behaves_like "a saved navigation destination", "operator_briefing"
  include_examples "a navigation provider"

  it "ranks exact and prefix matches ahead of earlier alphabetical substrings before limiting" do
    OperatorBriefing::BriefingTopic.create!(repository:, slug: "april", title: "April Release")
    OperatorBriefing::BriefingTopic.create!(repository:, slug: "release", title: "Release")

    expect(dispatch(limit: 1).search(provider_id, "release")[:targets]).to match([
      include(title: "Release", matchKind: "exact")
    ])
    expect(dispatch(limit: 2).search(provider_id, "release")[:targets]).to match([
      include(title: "Release", matchKind: "exact"),
      include(id: target_id, matchKind: "prefix")
    ])
  end

  it "applies the invocation's narrower repository scope before limiting either lookup" do
    allowed = Factories.repository(user:)
    visible = OperatorBriefing::BriefingTopic.create!(repository: allowed, slug: "web", title: "Web release")
    visible_id = "entity:operator_briefing.topic:#{visible.id}"
    context = Navigation::Dispatch::Context.new(
      user:, repository_ids: [ allowed.id ], repository_id: nil, page: nil, category: "all",
      limit: 1, deadline: Float::INFINITY, report_failure: -> { }
    )
    provider = OperatorBriefing::TopicNavigation
    expect(provider.search(query, context)).to contain_exactly(include(id: visible_id))
    expect(provider.resolve([ target_id, visible_id ], context.with(limit: 2)))
      .to contain_exactly(include(id: visible_id))
  end

  it "distinguishes equal titles in All and refreshes saved identities after rename and deletion" do
    other = OperatorBriefing::BriefingTopic.create!(repository:, slug: "mobile", title: topic.title)
    other_id = "entity:operator_briefing.topic:#{other.id}"
    hits = dispatch.search(provider_id, query).fetch(:targets)
    expect(hits).to contain_exactly(
      include(id: target_id, slug: topic.slug, category: "all", breadcrumbs: [ "Briefing", repository.slug ]),
      include(id: other_id, slug: other.slug, category: "all", breadcrumbs: [ "Briefing", repository.slug ])
    )
    expect(dispatch(category: "jobs").search(provider_id, query)[:targets]).to be_empty
    expect(dispatch(limit: 1).search(provider_id, query)[:targets].size).to eq(1)

    topic.update!(title: "New title")
    other.destroy!
    expect(dispatch.resolve([ other_id, "#{target_id}x", target_id ])).to include(
      failed: false, targets: [ include(id: target_id, title: "New title", url: canonical_url) ]
    )
  end

  it "searches literal title text only and never returns revision contents" do
    topic.update!(title: "Release 50%_complete")
    topic.revisions.create!(revision_number: 1, generated_at: Time.current, narrative: "Private notes")
    OperatorBriefing::BriefingTopic.create!(repository:, slug: "other", title: "Release 50xxcomplete")
    expect(dispatch.search(provider_id, "Private")[:targets]).to be_empty
    hits = nil
    expect {
      hits = dispatch.search(provider_id, "50%_").fetch(:targets)
    }.not_to change(OperatorBriefing::Briefing, :count)
    expect(hits).to contain_exactly(include(id: target_id))
    expect(hits.to_json).not_to include("Private notes")
  end

  it "uses the request locale and rejects stale scope after membership loss even for an admin" do
    user.update!(locale: "la")
    # Mint the scope the way the client does: from the bootstrap payload, so it
    # reflects the request-time plugin set and locale.
    get api_v1_app_bootstrap_path
    scope = response.parsed_body.fetch("go_to").fetch("scope")
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ target_id ] }, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("targets")).to contain_exactly(
      include("breadcrumbs" => [ "Compendium", repository.slug ])
    )

    membership.destroy!
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ target_id ] }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(dispatch.search(provider_id, query)).to eq(targets: [], failed: false)
    expect(dispatch.resolve([ target_id ])).to eq(targets: [], failed: false)
  end

  it "withdraws discovery and resolution when disabled or unloaded" do
    plugin = PluginRecord.find_by!(name: "operator_briefing")
    expect(dispatch.resolve([ target_id ])[:targets]).to include(include(id: target_id))
    plugin.update!(enabled: false)
    expect(dispatch.search(provider_id, query)[:targets]).to be_empty
    expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
    plugin.update!(enabled: true)
    Syrus::PluginRegistry.reset!
    expect(dispatch.search(provider_id, query)[:targets]).to be_empty
    expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
  end
end
