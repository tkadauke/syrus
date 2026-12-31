require "rails_helper"
require_relative "../../support/shared_examples/navigation_provider"

RSpec.describe "Go to title providers" do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:repository) { Factories.repository(user:, name: "atlas") }
  let(:job) { Factories.job_record(repository:, issue_title: "Atlas", state: "closed") }
  let(:epic) { Factories.epic(repository:, title: "Atlas", number: 8123, state: "archived") }
  let(:chat) { ChatSession.create!(user:, repository:, title: "Atlas") }

  before do
    # Keep the real boot registrations and remove the optional search index.
    snapshot = Syrus::PluginRegistry.boot_snapshot
    Syrus::PluginRegistry.restore(snapshot.with(plugins: snapshot.plugins.reject { |plugin| plugin.name == "global_search" }))
  end

  def dispatch(**options)
    Navigation::Dispatch.new(Navigation::Catalog.new(user), options)
  end

  def search(key, query = "atlas", **options)
    result = dispatch(**options).search("core.#{key}", query)
    expect(result[:failed]).to be(false)
    result.fetch(:targets)
  end

  context "with a saved Job" do
    before { job }
    let(:provider_id) { "core.jobs" }
    let(:owner_id) { provider_id }
    let(:query) { "atlas" }
    let(:target_id) { "slug:JOB:#{job.id}" }
    let(:canonical_url) { "/jobs/#{job.slug}" }

    include_examples "a navigation provider"
  end

  it "uses public identities and round-trips All hits to their own SPA routes" do
    { jobs: [ job, "slug:JOB:#{job.id}", job.slug ],
      epics: [ epic, "slug:EPIC:#{epic.number}", epic.slug ],
      chats: [ chat, "slug:CHAT:#{chat.id}", chat.id.to_s ],
      repositories: [ repository, "repository:#{repository.id}", repository.id.to_s ] }.each do |key, (record, id, ref)|
      hit = search(key).sole
      expect(hit).to include(id:, matchKind: "exact", repository: repository.slug,
        repositoryId: repository.id, status: be_present, slug: be_present, url: "/#{key}/#{ref}")
      expect(Rails.application.routes.recognize_path(hit[:url])).to include(controller: "spa", action: "show", id: ref)
      expect(hit[:title]).to eq(record == repository ? repository.name : record.title)
      next if record == repository

      expect(hit[:parentId]).to eq("repository:#{repository.id}")
      expect(hit[:aliases]).to include("#{repository.slug} #{record.title}")
      resolution = SlugRefs::Resolver.resolve(hit[:slug], user:)
      expect(resolution.record).to eq(record)
      expect(resolution.to_h[:web_path]).to eq(hit[:url])
    end
  end

  it "ranks by match quality before context and limit, with a stable tiebreaker" do
    other = Factories.repository(user:)
    same = Factories.job_record(repository: other, issue_title: "ATLAS")
    prefix = Factories.job_record(repository:, issue_number: 43, issue_title: "Atlas planning")
    partial = Factories.job_record(repository:, issue_number: 44, issue_title: "Fix Atlas")
    tied = Factories.job_record(repository:, issue_number: 45, issue_title: "Fix Atlas", updated_at: partial.updated_at)
    expect(job).to be_closed
    hits = search(:jobs, " AtLaS ", repositoryId: other.id)
    expect(hits.pluck(:slug, :matchKind)).to eq([
      [ same.slug, "exact" ], [ job.slug, "exact" ], [ prefix.slug, "prefix" ],
      [ partial.slug, "fuzzy" ], [ tied.slug, "fuzzy" ]
    ])
    expect(search(:jobs, repositoryId: repository.id, limit: 1)).to contain_exactly(include(slug: job.slug))
  end

  it "matches literal wildcards and ignores body-only hits" do
    Factories.job_record(repository:, issue_title: "Unrelated", issue_body: "Atlas")
    expect(search(:jobs)).to be_empty
    literal = Factories.job_record(repository:, issue_number: 43, issue_title: "100%_done!")
    expect(search(:jobs, "%_")).to contain_exactly(include(slug: literal.slug))
  end

  it "finds archived repositories by owner/name, with no duplicate for a name match" do
    repository.update!(archived_at: Time.current)
    expect(search(:repositories, "ACME/ATLAS")).to contain_exactly(include(slug: repository.slug, matchKind: "exact"))
    expect(search(:repositories, "at")).to contain_exactly(include(slug: repository.slug, matchKind: "prefix"))
    expect(search(:repositories, "me/at")).to contain_exactly(include(matchKind: "fuzzy"))
    expect(search(:repositories, category: "navigation")).to be_empty
  end

  it "reopens a title hit as the same repository overview in Navigation" do
    repository
    hit = search(:repositories).sole
    overview = dispatch(category: "navigation").resolve([ hit.fetch(:id) ]).fetch(:targets).sole
    expect(overview).to include(hit.slice(:id, :owner, :url).merge(title: repository.slug, category: "navigation"))
  end

  it "fills only the selected empty entity tab and respects category during re-resolution" do
    expected = { "jobs" => job.slug, "epics" => epic.slug, "chats" => "CHAT-#{chat.id}" }
    Factories.job_record(repository:, issue_number: 43, issue_title: "Latest")
    expected.each do |key, slug|
      expect(search(key, category: key)).to contain_exactly(include(category: key, slug:))
      expect(search(key, "")).to be_empty
      hit = search(key, "", category: key, repositoryId: repository.id, limit: 1).sole
      expect(hit[:category]).to eq(key)
      expect(search(key, category: "navigation")).to be_empty
      expect(dispatch(category: "navigation").resolve([ hit[:id] ])[:targets]).to be_empty
    end
  end

  it "boosts only the latest repository attachment before limiting same-title Chats" do
    other = Factories.repository(user:)
    original = ChatSession.create!(user:, repository:, title: "Atlas", updated_at: 1.day.ago)
    chat.chat_attachments.create!(attachable: other)

    { repository => original, other => chat }.each do |current, expected|
      hit = search(:chats, repositoryId: current.id, limit: 1).sole
      expect(hit).to include(id: "slug:CHAT:#{expected.id}", repositoryId: current.id, repository: current.slug)
    end
  end

  it "checks participation, hiding, unhiding, deletion and repository metadata independently" do
    private_repo = Factories.repository
    session = ChatSession.create!(user: private_repo.user, repository: private_repo, title: "Atlas")
    id = "slug:CHAT:#{session.id}"
    expect(search(:chats)).to be_empty
    participant = session.chat_participants.create!(user:, role: "member")
    hit = search(:chats).sole
    expect(hit[:id]).to eq(id)
    expect(hit.slice(:repositoryId, :parentId, :repository)).to be_empty
    expect(hit.to_json).not_to include(private_repo.slug)
    participant.update!(hidden_at: Time.current)
    expect(search(:chats)).to be_empty
    expect(dispatch.resolve([ id ])[:targets]).to be_empty
    participant.update!(hidden_at: nil)
    expect(dispatch.resolve([ id ])[:targets]).to contain_exactly(include(id:))
    session.update!(deleted_at: Time.current)
    expect(dispatch.resolve([ id ])[:targets]).to be_empty
  end

  it "rechecks grants even for a previous catalog, drops stale IDs and refreshes labels" do
    foreign = Factories.repository
    grant = foreign.repository_memberships.create!(user:, role: "read")
    work = Factories.job_record(repository: foreign, issue_title: "Atlas")
    plan = Factories.epic(repository: foreign, title: "Atlas")
    ids = [ "slug:JOB:#{work.id}", "slug:EPIC:#{plan.number}", "repository:#{foreign.id}" ]
    catalog = Navigation::Catalog.new(user)
    work.update!(issue_title: "Renamed")
    expect(dispatch.resolve(ids + ids + [ "slug:JOB:0", "slug:JOB:9999999999999999999", "slug:EPIC:missing" ]))
      .to include(failed: false, targets: [ include(title: "Renamed"), include(slug: plan.slug), include(slug: foreign.slug) ])
    grant.destroy!
    expect(Navigation::Dispatch.new(catalog, {}).resolve(ids)).to eq(failed: false, targets: [])
    %w[jobs epics repositories].each { |key| expect(search(key)).to be_empty }
  end

  it "withholds interactive destinations from delegated invocations" do
    id = "slug:JOB:#{job.id}"
    invocation = Struct.new(:allowed_repository_ids).new([ repository.id ])
    Current.set(session: Struct.new(:invocation_context).new(invocation)) do
      expect(search(:jobs)).to be_empty
      expect(dispatch.resolve([ id ])[:targets]).to be_empty
    end
  end

  def queries
    count = 0
    callback = ->(event) { count += 1 if event.payload[:sql].match?(/\bSELECT\b/i) && event.payload[:name] != "SCHEMA" }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    count
  end

  it "keeps search and saved Chat lookup query counts independent of batch size" do
    ids = 6.times.map do
      session = ChatSession.create!(user:, repository: Factories.repository(user:), title: "Atlas")
      "slug:CHAT:#{session.id}"
    end
    catalog = Navigation::Catalog.new(user)
    measure = lambda do |limit|
      queries do
        service = Navigation::Dispatch.new(catalog, { limit: })
        expect(service.search("core.chats", "atlas")[:targets].size).to eq(limit)
        expect(service.resolve(ids)[:targets].pluck(:id)).to eq(ids.first(limit))
      end
    end
    measure.call(1)
    single = measure.call(1)
    expect(measure.call(ids.size)).to be <= single
  end

  it "uses current policy contributions for both discovery and resolution" do
    work = Factories.job_record(repository:, issue_title: "Atlas", origin: "private_tasks", origin_id: "7")
    id = "slug:JOB:#{work.id}"
    with_job_visibility_restriction(origin: "private_tasks", visible_origin_ids: []) do
      expect(search(:jobs)).to be_empty
      expect(dispatch.resolve([ id ])[:targets]).to be_empty
    end
    expect(dispatch.resolve([ id ])[:targets]).to contain_exactly(include(id:))
  end

  it "keeps a direct Chat share visible only until revoked, even for an administrator" do
    session = ChatSession.create!(user:, title: "Atlas")
    id = "slug:CHAT:#{session.id}"
    share = session.chat_shares.create!(target: admin, shared_by_user: user)
    catalog = Navigation::Catalog.new(admin)
    expect(Navigation::Dispatch.new(catalog, {}).search("core.chats", "Atlas")[:targets]).to contain_exactly(include(id:))
    share.destroy!
    expect(Navigation::Dispatch.new(catalog, {}).resolve([ id ])[:targets]).to be_empty
  end

  it "localizes presentation without changing saved identity" do
    id = "slug:JOB:#{job.id}"
    %i[en de la].each do |locale|
      I18n.with_locale(locale) do
        expect(dispatch.resolve([ id ])[:targets]).to contain_exactly(
          include(id:, status: I18n.t!("services.navigation.states.closed"), subtitle: I18n.t!("services.navigation.jobs"))
        )
      end
    end
  end
end
