require "rails_helper"

RSpec.describe "Smart folder navigation" do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }

  # Keep the functional assertions independent of cold plugin autoload time
  # on shared workers. Dispatch deadline behavior has separate request coverage.
  before do
    stub_const("Navigation::Catalog::CORE_METADATA_LIMIT", 5.0)
    stub_const("Navigation::Dispatch::PROVIDER_BUDGET", 5.0)
    stub_const("Navigation::Dispatch::BUDGET", 10.0)
  end

  after { Current.api_user = nil }

  def personal(subject, name, owner = user)
    owner.smart_folders.create!(subject_type: subject, kind: "user_defined", name:, filter: { "and" => [] })
  end

  def dispatch(account = user, category: "navigation")
    Current.api_user = account
    Navigation::Dispatch.new(Navigation::Catalog.new(account), category:, page: "/notifications", limit: 40)
  end

  def search(query, **options)
    dispatch(**options).search("core.folders", query).fetch(:targets)
  end

  it "distinguishes equal names and searches their parents from an unrelated page" do
    doc = personal("design_doc", "Blocked")
    jobs = "folder:job:global:builtin:blocked"
    epics = "folder:epic:global:builtin:epics_blocked"
    docs = "folder:design_doc:global:personal:#{doc.id}"
    expect(search("blocked", category: "all")).to include(
      include(id: jobs, breadcrumbs: %w[Dashboard Jobs], url: %r{\A/dashboard/jobs\?smart_folder_id=\d+\z}),
      include(id: epics, breadcrumbs: %w[Dashboard Epics]),
      include(id: docs, breadcrumbs: [ "Design Docs" ], url: "/design_docs?smart_folder_id=#{doc.id}")
    )
    expect(SmartFolder.builtins(:job).find_by!(name: "Blocked").builtin_key).to eq("blocked")
    expect(search("docs blocked").pluck(:id)).to eq([ docs ])
    expect(search("blocked jobs").pluck(:id)).to eq([ jobs ])
    expect(search("blocked", category: "jobs")).to be_empty
  end

  it "rechecks ownership and follows edits and deletion without exposing the filter" do
    mine = personal("workflow", "Watch list")
    theirs = personal("workflow", "Watch list", admin)
    id = "folder:workflow:global:personal:#{mine.id}"
    expect(search("watch list").pluck(:id)).to eq([ id ])
    mine.update!(name: "Renamed")
    rows = dispatch.resolve([ id, "folder:workflow:global:personal:#{theirs.id}", "folder:job:global:personal:#{mine.id}" ])[:targets]
    expect(rows).to contain_exactly(include(title: "Renamed", url: "/dashboard/workflows?smart_folder_id=#{mine.id}"))
    expect(rows.first.keys).not_to include(:filter, :count)
    mine.destroy!
    expect(dispatch.resolve([ id ])[:targets]).to be_empty
  end

  it "only opens repository folders inside accessible repositories" do
    repo = Factories.repository(user:, name: "nebula")
    hidden = Factories.repository(user: admin)
    folder = personal("sdlc_pipeline", "At risk")
    id = "folder:sdlc_pipeline:repo.#{repo.id}:personal:#{folder.id}"
    expect(search("nebula risk")).to contain_exactly(include(id:, repositoryId: repo.id, repository: repo.slug,
      url: "/repositories/#{repo.id}/plugin/sdlc-pipeline?smart_folder_id=#{folder.id}"))
    expect(dispatch.resolve([ id.sub("repo.#{repo.id}", "global"), id.sub("repo.#{repo.id}", "repo.#{hidden.id}") ])[:targets]).to be_empty
    expect(search("pipeline mine")).to include(include(id: "folder:sdlc_pipeline:repo.#{repo.id}:builtin:sdlc_pipeline_mine"))
  end

  it "uses each concrete repository tab as the parent of the same saved folder" do
    repos = %w[alpha beta].map { |name| Factories.repository(user:, name:) }
    folder = personal("sdlc_pipeline", "Blocked")
    ids = repos.map { |repo| "folder:sdlc_pipeline:repo.#{repo.id}:personal:#{folder.id}" }
    rows = dispatch.resolve(ids).fetch(:targets)
    expect(rows.pluck(:id)).to match_array(ids)
    parents = dispatch.resolve(rows.pluck(:parentId)).fetch(:targets).index_by { |row| row[:id] }
    catalog = Navigation::Catalog.new(user)
    rows.each do |row|
      tab = row[:url].split("?").first
      expect(parents.fetch(row[:parentId])[:url]).to eq(tab)
      [ tab, row[:url] ].each do |route|
        Navigation::Visit.new(catalog, navigation_route: route, foreground: true).record
      end
    end
    history = Navigation::History.snapshot(catalog, [])
    rows.each do |row|
      expect(history[:usage].fetch(row[:parentId])[:frequency]).to be_positive
      expect(NavigationUsage.find_by!(user:, target_id: row[:id]).parent_id).to eq(row[:parentId])
    end
  end

  it "distinguishes repository and admin views of the same registered subject" do
    plugin = PluginRecord.find_by!(name: "agent_insights")
    enabled = plugin.enabled?
    plugin.update!(enabled: true)
    repo = Factories.repository(user:)
    global = "folder:agent_insight:global:builtin:agent_insights_pending"
    scoped = global.sub("global", "repo.#{repo.id}")
    expect(dispatch.resolve([ global, scoped ])[:targets]).to contain_exactly(
      include(id: scoped, url: %r{\A/repositories/#{repo.id}/plugin/insights\?smart_folder_id=\d+\z})
    )
    expect(dispatch(admin).resolve([ global ])[:targets]).to contain_exactly(
      include(id: global, url: %r{\A/admin/insights\?smart_folder_id=\d+\z})
    )
  ensure
    plugin&.update!(enabled:)
  end

  it "withdraws disabled plugin subjects even when their records remain" do
    folder = personal("design_doc", "Project brief")
    id = "folder:design_doc:global:personal:#{folder.id}"
    expect(search("project brief")).to include(include(id:))
    plugin = PluginRecord.find_by!(name: "design_docs")
    plugin.update!(enabled: false)
    expect(search("project brief")).to be_empty
    expect(dispatch.resolve([ id ])[:targets]).to be_empty
  ensure
    plugin&.update!(enabled: true)
  end

  it "gates admin subjects and uses localized built-in names" do
    ids = %w[folder:admin_user:global:builtin:admins folder:admin_queue:global:builtin:failed_today folder:spawned_process:global:builtin:running]
    expect(dispatch.resolve(ids)[:targets]).to be_empty
    expect(dispatch(admin).resolve(ids)[:targets].pluck(:url).map { |url| url.split("?").first }).to eq(%w[/admin/users /admin/queue/failed /admin/processes])
    I18n.with_locale(:de) do
      expect(search("blockiert")).to include(include(title: "Blockiert", category: "navigation", icon: "folder"))
    end
  end

  it "opens queue failure presets on the failed tab in search and mixed batches" do
    failures = %w[failed_today failed_this_hour].map { |key| "folder:admin_queue:global:builtin:#{key}" }
    runs = "folder:admin_queue:global:builtin:admin_queue_runs"
    expected = failures.map { |id| include(id:, url: %r{\A/admin/queue/failed\?smart_folder_id=\d+\z}) }

    expect(dispatch(admin).search("core.folders", "failed")[:targets]).to include(*expected)
    expect(dispatch(admin).resolve([ *failures, runs ])[:targets]).to contain_exactly(
      *expected, include(id: runs, url: %r{\A/admin/queue\?smart_folder_id=\d+\z})
    )
  end

  it "rejects unregistered parent paths and other query parameters" do
    remove = SmartFolder.register_subject!("unlinked", label: "Unlinked", effective_filter_contract: :smart_folder_resolution,
      path: ->(**) { "/dashboard/jobs" })
    folder = personal("unlinked", "Nowhere")
    expect(search("nowhere")).to be_empty
    expect(dispatch.resolve([ "folder:unlinked:global:personal:#{folder.id}" ])[:targets]).to be_empty
    routes = [ "/dashboard/jobs?smart_folder_id=:folder_id" ]
    expect(Navigation::Target.authorized_route?("/dashboard/jobs?smart_folder_id=2&action=edit", routes)).to be(false)
    expect(Navigation::Target.authorized_route?("/dashboard/jobs?smart_folder_id=wrong", routes)).to be(false)
  ensure
    remove&.call
  end

  it "keeps batch reads independent of the number of folders" do
    ids = 20.times.map { |n| "folder:repository:global:personal:#{personal("repository", "List #{n}").id}" }
    reads = lambda do |batch|
      service = dispatch
      sql = []
      collect = ->(event) { sql << event.payload[:sql] if event.payload[:sql].match?(/FROM .*smart_folders/i) }
      ActiveSupport::Notifications.subscribed(collect, "sql.active_record") do
        expect(service.resolve(batch)[:targets].pluck(:id)).to eq(batch)
      end
      sql.size
    end
    expect(reads.call(ids)).to be <= reads.call(ids.first(1))
  end
end
