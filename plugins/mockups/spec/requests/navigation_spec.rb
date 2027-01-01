require "rails_helper"
require_relative "../../../../spec/support/shared_examples/navigation_provider"

RSpec.describe "Mockup navigation", type: :request do
  let(:user) { Factories.user }
  let(:provider_id) { "mockups.saved" }
  let(:owner_id) { provider_id }
  let(:query) { "sketch" }
  let!(:mockup) { publish(user, "Navigation sketch") }
  let(:target_id) { "entity:mockups.mockup:#{mockup.id}" }
  let(:canonical_url) { "/mockups/#{mockup.slug}" }

  def publish(owner, title)
    chat = ChatSession.create!(user: owner, title: "Private planning")
    panel = PreviewPanel::Service.open!(chat_session: chat, title:, files: { "index.html" => "secret source" })
    Mockups::Mockup.record_publish!(panel:, user: owner, title:, chat_session: chat)
  end

  def dispatch(**params) = Navigation::Dispatch.new(Navigation::Catalog.new(user), params)

  def search(term, **params)
    dispatch(**params).search(provider_id, term).fetch(:targets)
  end

  it_behaves_like "a saved navigation destination", "mockups"
  include_examples "a navigation provider"

  it "matches titles and display references in All and links to the real detail page" do
    [ "SKETCH", mockup.slug.downcase, mockup.id.to_s ].each do |term|
      expect(search(term)).to contain_exactly(include(id: target_id, title: mockup.title, slug: mockup.slug,
        category: "all", url: canonical_url, breadcrumbs: [ "Mockups" ]))
    end
    expect(search(query, category: "navigation")).to be_empty
    sign_in_as(user)
    get "/api/v1/app/mockups/#{mockup.slug}"
    expect(response.parsed_body.dig("mockup", "app_path")).to eq(canonical_url)
  end

  it "prioritizes exact references within a bounded literal search" do
    publish(user, "Another sketch for #{mockup.slug}")
    expect(search(mockup.slug, limit: 1)).to contain_exactly(include(id: target_id, matchKind: "exact"))
    expect(search(query, limit: 1).size).to eq(1)
    [ " ", "%", "_", "secret source", "Private planning" ].each { |term| expect(search(term)).to be_empty }
    expect(search(query).to_json).not_to match(/secret source|Private planning/)
  end

  it "resolves current localized metadata after republication and drops deleted identities" do
    panel = mockup.preview_panel
    PreviewPanel::Service.new(panel).update!(files: { "index.html" => "revised" })
    Mockups::Mockup.record_publish!(panel:, user:, title: "Revised")
    expect(search(query)).to be_empty
    I18n.with_locale(:la) do
      expect(dispatch.resolve([ target_id ])[:targets]).to contain_exactly(
        include(id: target_id, title: "Revised", url: canonical_url, breadcrumbs: [ "Exemplaria" ])
      )
    end
    mockup.destroy!
    expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
  end

  it "omits unpublished mockups and scratch panels from discovery and resolution" do
    mockup.update!(published_at: nil)
    mockup.chat_session.preview_panels.create!(title: "Scratch sketch", state: "open")
    expect(search(query)).to be_empty
    expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
  end

  it "checks panel access for each batch member, including read-only shares and revocation" do
    owner = Factories.user(email_address: "owner@example.com")
    shared = publish(owner, "Shared sketch")
    shared_id = "entity:mockups.mockup:#{shared.id}"
    ids = [ shared_id, target_id, "#{target_id}oops" ]
    expect(search(shared.slug)).to be_empty
    expect(dispatch.resolve(ids)[:targets].pluck(:id)).to eq([ target_id ])

    share = ChatShare.create!(chat_session: shared.chat_session, target: user, shared_by_user: owner)
    expect(search(shared.slug)).to contain_exactly(include(id: shared_id))
    expect(dispatch.resolve(ids)[:targets].pluck(:id)).to eq([ shared_id, target_id ])
    share.destroy!
    expect(search(query).pluck(:id)).to eq([ target_id ])
    expect(dispatch.resolve(ids)[:targets].pluck(:id)).to eq([ target_id ])
  end

  it "rejects delegated navigation even when the account can see the mockup" do
    job = Factories.job_with_run(user:, issue_number: 101, run_attrs: { state: "running" })
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)
    scope = Navigation::Catalog.new(user).as_json[:scope]
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ target_id ] },
      headers: { "Authorization" => "Bearer #{token}" }, as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it "withdraws discovery and saved identities when disabled or unloaded" do
    plugin = PluginRecord.find_by!(name: "mockups")
    expect(search(query)).to include(include(id: target_id))
    plugin.update!(enabled: false)
    expect(search(query)).to be_empty
    expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
    plugin.update!(enabled: true)
    expect(search(query)).to include(include(id: target_id))
    Syrus::PluginRegistry.reset!
    expect(search(query)).to be_empty
    expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
  end
end
