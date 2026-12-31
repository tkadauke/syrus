require "rails_helper"

RSpec.describe "Navigation smart folders", type: :request do
  # The first account becomes the admin, so create it before the member.
  let!(:admin) { Factories.user(global_role: "admin") }
  let(:member) { Factories.user(global_role: "user") }

  # Built-in rows are created on first need; most examples start with them in
  # place so the first bootstrap stays inside the provider's metadata budget.
  before { SmartFolder.ensure_builtins! }

  def sign_in_and_scope(user)
    sign_in_as(user)
    get api_v1_app_bootstrap_path
    response.parsed_body.fetch("go_to").fetch("scope")
  end

  def targets(action, scope, expected: :ok, **params)
    post "/api/v1/app/navigation/#{action}", params: { scope:, limit: 40 }.merge(params), as: :json
    expect(response).to have_http_status(expected)
    expected == :ok ? response.parsed_body.fetch("targets") : nil
  end

  def search(scope, query) = targets(:search, scope, provider: "core.folders", query:)
  def resolve(scope, *ids) = targets(:resolve, scope, ids:)
  def folder_id(subject, key) = "folder:#{subject}:global:builtin:#{key}"
  def builtin_row(subject, name) = SmartFolder.builtin.find_by!(subject_type: subject, name:)

  # A plugin subject with its own page, registered like a bundled plugin's.
  def register_docs_subject(path: "/docs_test", admin_page: false)
    builtins = [ { key: "docs_blocked", name: "Blocked", visibility: :always, filter: { "and" => [] } } ]
    teardown = SmartFolder.register_subject!("docs_test", builtins:, label: "Docs", effective_filter_contract: :smart_folder_resolution,
      path: ->(**query) { query.compact_blank.empty? ? path : "#{path}?#{query.compact_blank.to_query}" })
    page = { id: "docs_test.index", label: "Docs", path:, component: "docs_test/Docs", order: 5 }
    provider = Class.new do
      define_singleton_method(:sidebar_pages) { admin_page ? [] : [ page ] }
      define_singleton_method(:admin_pages) { admin_page ? [ page ] : [] }
    end
    allow(Syrus::Plugin::Surface).to receive(:contributions).and_call_original
    allow(Syrus::Plugin::Surface).to receive(:contributions).with(:sidebar_pages).and_return([ provider ])
    allow(Syrus::Plugin::Surface).to receive(:contributions).with(:admin_pages).and_return([ provider ])
    (@teardowns ||= []) << teardown
    SmartFolder.ensure_builtins_for_subject!("docs_test")
    teardown
  end

  # The subject registry is process-wide, so every example removes what it added.
  after { @teardowns&.each(&:call) }

  it "registers once as a core provider in the navigation category" do
    sign_in_and_scope(member)

    provider = response.parsed_body.dig("go_to", "providers").find { |entry| entry["id"] == "core.folders" }
    expect(provider).to include("plugin" => "core", "categories" => include("navigation"))
    expect(provider["owns"]).to include("folder:job", "folder:epic", "folder:workflow", "folder:repository")
  end

  describe "equal names under different parents" do
    before { register_docs_subject }

    it "keeps one identity, canonical URL and parent breadcrumb for each Blocked folder" do
      scope = sign_in_and_scope(member)
      hits = search(scope, "blocked")

      by_id = hits.index_by { |hit| hit["id"] }
      expect(by_id.keys).to include(folder_id("job", "blocked"), folder_id("epic", "epics_blocked"), folder_id("docs_test", "docs_blocked"))
      expect(by_id.fetch(folder_id("job", "blocked"))).to include(
        "title" => "Blocked", "url" => "/dashboard/jobs?smart_folder_id=#{builtin_row('job', 'Blocked').id}",
        "breadcrumbs" => [ "Dashboard", "Jobs" ], "parentId" => "page:core.dashboard.jobs:global", "owner" => "core.folders"
      )
      expect(by_id.fetch(folder_id("epic", "epics_blocked"))).to include(
        "url" => "/dashboard/epics?smart_folder_id=#{builtin_row('epic', 'Blocked').id}", "breadcrumbs" => [ "Dashboard", "Epics" ]
      )
      expect(by_id.fetch(folder_id("docs_test", "docs_blocked"))).to include(
        "url" => "/docs_test?smart_folder_id=#{builtin_row('docs_test', 'Blocked').id}", "breadcrumbs" => [ "Docs" ]
      )
    end

    it "answers qualified terms only with the folder under that parent" do
      scope = sign_in_and_scope(member)

      expect(search(scope, "blocked jobs").pluck("id")).to eq([ folder_id("job", "blocked") ])
      expect(search(scope, "jobs blocked").pluck("id")).to eq([ folder_id("job", "blocked") ])
      expect(search(scope, "epics blocked").pluck("id")).to eq([ folder_id("epic", "epics_blocked") ])
      expect(search(scope, "blocked docs").pluck("id")).to eq([ folder_id("docs_test", "docs_blocked") ])
    end

    it "ranks the folder under the page the user is on first" do
      scope = sign_in_and_scope(member)
      hits = targets(:search, scope, provider: "core.folders", query: "blocked", page: "/dashboard/epics")

      expect(hits.first["id"]).to eq(folder_id("epic", "epics_blocked"))
    end

    it "does not fall back to unrelated dashboards or folders for a parent name or unknown term" do
      scope = sign_in_and_scope(member)

      expect(search(scope, "dashboard")).to be_empty
      expect(search(scope, "docs")).to be_empty
      expect(search(scope, "jobs").pluck("breadcrumbs").uniq).to eq([ [ "Dashboard", "Jobs" ] ])
      expect(search(scope, "blocked workflows")).to be_empty
      expect(search(scope, "zzzunknown")).to be_empty
    end
  end

  describe "core subjects" do
    it "opens every subject's folders on the canonical dashboard path" do
      admin_scope = sign_in_and_scope(admin)
      paths = { "job" => dashboard_jobs_path, "epic" => dashboard_epics_path, "workflow" => dashboard_workflows_path,
                "repository" => repositories_path, "admin_user" => admin_users_path, "admin_queue" => admin_queue_root_path,
                "spawned_process" => admin_processes_path }
      paths.each do |subject, path|
        key = SmartFolder.builtins_for_subject(subject).first.fetch(:key)
        row = resolve(admin_scope, folder_id(subject, key)).first
        expect(row).to include("url" => "#{path}?smart_folder_id=#{SmartFolder.builtin.find_by!(subject_type: subject).id}"), subject
      end
    end

    it "localizes built-in names and the parent breadcrumb" do
      member.update!(locale: "de")
      scope = sign_in_and_scope(member)

      row = resolve(scope, folder_id("job", "waiting_for_answer")).first
      expect(row["title"]).to eq(Navigation::FrontendText.t("nav:smart_folder.names.waiting_for_answer", locale: "de"))
      expect(row["breadcrumbs"]).to eq([ I18n.t("navigation.groups.dashboard", locale: :de), I18n.t("navigation.pages.dashboard_jobs.title", locale: :de) ])
    end

    it "withholds admin subjects from a member and offers them to an admin" do
      ids = [ folder_id("admin_queue", "failed_today"), folder_id("admin_user", "admins"), folder_id("spawned_process", "running") ]

      member_scope = sign_in_and_scope(member)
      expect(resolve(member_scope, *ids)).to be_empty
      expect(search(member_scope, "failed today")).to be_empty

      admin_scope = sign_in_and_scope(admin)
      expect(resolve(admin_scope, *ids).pluck("id")).to eq(ids)
      expect(search(admin_scope, "failed today").first).to include("id" => ids.first)
    end

    it "ignores a supplied title, URL or owner" do
      scope = sign_in_and_scope(member)

      row = targets(:resolve, scope, ids: [ folder_id("job", "blocked") ], title: "x", url: "//evil", owner: "core.pages").first
      expect(row).to include("title" => "Blocked", "owner" => "core.folders")
      expect(row["url"]).to start_with("/dashboard/jobs?smart_folder_id=")
    end

    it "does not resolve malformed, unknown or wrongly scoped identities" do
      scope = sign_in_and_scope(member)
      ids = [ "folder:job:repository.7:builtin:blocked", "folder:job:global:builtin:nope", "folder:nope:global:builtin:blocked",
              "folder:job:global:other:blocked", "folder:job:global:builtin:blocked:extra", "folder:job:global:personal:0" ]

      expect(resolve(scope, *ids)).to be_empty
      expect(resolve(scope, folder_id("job", "blocked"))).not_to be_empty
    end
  end

  describe "personal folders" do
    def personal(user, name, subject: "job")
      user.smart_folders.create!(name:, kind: "user_defined", subject_type: subject, filter: { "and" => [] }, position: 0)
    end

    it "offers the owner's folder by durable identity and canonical URL" do
      folder = personal(member, "Needs attention")
      scope = sign_in_and_scope(member)

      hit = search(scope, "needs attention").first
      expect(hit).to include("id" => "folder:job:global:personal:#{folder.id}", "title" => "Needs attention",
        "url" => "/dashboard/jobs?smart_folder_id=#{folder.id}", "breadcrumbs" => [ "Dashboard", "Jobs" ])
      expect(resolve(scope, hit["id"]).pluck("url")).to eq([ hit["url"] ])
    end

    it "never offers or resolves another user's folder" do
      foreign = personal(admin, "Private view")
      scope = sign_in_and_scope(member)

      expect(search(scope, "private view")).to be_empty
      expect(resolve(scope, "folder:job:global:personal:#{foreign.id}")).to be_empty
    end

    it "keeps a folder on the subject it was saved under and withholds it with that subject" do
      folder = personal(member, "Queue triage", subject: "admin_queue")
      scope = sign_in_and_scope(member)

      expect(resolve(scope, "folder:admin_queue:global:personal:#{folder.id}")).to be_empty
      expect(resolve(scope, "folder:job:global:personal:#{folder.id}")).to be_empty
    end

    it "rejects a stale scope after a rename or delete so clients refresh" do
      folder = personal(member, "Before")
      scope = sign_in_and_scope(member)
      id = "folder:job:global:personal:#{folder.id}"
      expect(resolve(scope, id).pluck("title")).to eq([ "Before" ])

      folder.update!(name: "After", updated_at: 1.minute.from_now)
      targets(:resolve, scope, expected: :conflict, ids: [ id ])
      fresh = sign_in_and_scope(member)
      expect(resolve(fresh, id).pluck("title")).to eq([ "After" ])

      folder.destroy!
      targets(:resolve, fresh, expected: :conflict, ids: [ id ])
      expect(resolve(sign_in_and_scope(member), id)).to be_empty
    end
  end

  describe "plugin subjects" do
    it "withdraws the subject's folders once its registration is removed" do
      teardown = register_docs_subject
      id = folder_id("docs_test", "docs_blocked")
      scope = sign_in_and_scope(member)
      expect(resolve(scope, id)).not_to be_empty

      teardown.call
      expect(resolve(sign_in_and_scope(member), id)).to be_empty
      expect(search(sign_in_and_scope(member), "blocked docs")).to be_empty
    end

    it "offers built-in folders before their list was ever opened, without reading dashboards" do
      SmartFolder.where(subject_type: "epic", kind: "builtin").delete_all
      expect(SmartFolder.where(subject_type: "epic")).to be_empty
      scope = sign_in_and_scope(member)
      # A provider that missed its metadata budget while reconciling leaves a
      # placeholder version; the client's refresh then succeeds. Bounded, so a
      # provider that keeps failing fails the example instead of hanging it.
      3.times { scope = sign_in_and_scope(member) if scope.split(".").include?("-") }
      expect(scope.split(".")).not_to include("-")

      expect(resolve(scope, folder_id("epic", "epics_blocked")).pluck("url")).to eq([ "/dashboard/epics?smart_folder_id=#{builtin_row('epic', 'Blocked').id}" ])
      expect(search(scope, "blocked epics").pluck("id")).to eq([ folder_id("epic", "epics_blocked") ])
      expect(resolve(scope, folder_id("job", "blocked"))).not_to be_empty
    end

    it "offers Agent Insights folders on the admin insights page to admins only" do
      PluginRecord.find_or_create_by!(name: "agent_insights").update!(enabled: true, disableable: true)
      Syrus::PluginRegistry.clear_plugin_record_cache!
      SmartFolder.ensure_builtins!
      id = folder_id("agent_insight", "agent_insights_pending")

      expect(resolve(sign_in_and_scope(member), id)).to be_empty
      row = resolve(sign_in_and_scope(admin), id).first
      expect(row).to include("id" => id, "url" => "/admin/insights?smart_folder_id=#{builtin_row('agent_insight', 'Pending').id}")
    end

    it "offers Agent Insights folders in a repository's Insights tab as well as the admin page" do
      PluginRecord.find_or_create_by!(name: "agent_insights").update!(enabled: true, disableable: true)
      Syrus::PluginRegistry.clear_plugin_record_cache!
      SmartFolder.ensure_builtins!
      repository = Factories.repository
      RepositoryMembership.create!(user: member, repository:, role: "read")
      row = builtin_row("agent_insight", "Pending")
      scoped = "folder:agent_insight:repository.#{repository.id}:builtin:agent_insights_pending"

      scope = sign_in_and_scope(member)
      # The first request autoloads the plugin's tab provider, which can spend
      # the provider's time budget in a cold test process; the second is warm.
      resolve(scope, scoped)
      expect(resolve(scope, scoped).first).to include("url" => "/repositories/#{repository.id}/plugin/insights?smart_folder_id=#{row.id}",
        "repositoryId" => repository.id)
      expect(search(scope, "pending").pluck("id")).to include(scoped)
      expect(resolve(scope, folder_id("agent_insight", "agent_insights_pending"))).to be_empty

      admin_hits = search(sign_in_and_scope(admin), "pending").pluck("id")
      expect(admin_hits).to include(folder_id("agent_insight", "agent_insights_pending"))
    end

    it "withholds folders of a subject whose page is not enabled" do
      register_docs_subject
      allow(Syrus::Plugin::Surface).to receive(:contributions).with(:sidebar_pages).and_return([])
      scope = sign_in_and_scope(member)

      expect(resolve(scope, folder_id("docs_test", "docs_blocked"))).to be_empty
    end

    it "offers folders of an admin-surface subject to admins only" do
      register_docs_subject(path: "/admin/docs_test", admin_page: true)
      id = folder_id("docs_test", "docs_blocked")

      expect(resolve(sign_in_and_scope(member), id)).to be_empty
      expect(resolve(sign_in_and_scope(admin), id).pluck("id")).to eq([ id ])
    end

    it "is withheld when the page's own authorization declines" do
      register_docs_subject
      page_provider = Syrus::Plugin::Surface.contributions(:sidebar_pages).first
      allow(page_provider).to receive(:sidebar_pages).and_return([ { id: "docs_test.index", label: "Docs", path: "/docs_test",
        component: "docs_test/Docs", authorize_path: ->(_path) { false } } ])

      expect(resolve(sign_in_and_scope(member), folder_id("docs_test", "docs_blocked"))).to be_empty
    end
  end

  describe "repository-scoped subjects" do
    let!(:repository) { Factories.repository }
    let!(:other) { Factories.repository }
    let(:scoped_id) { ->(repo, key = "sdlc_pipeline_mine") { "folder:sdlc_pipeline:repository.#{repo.id}:builtin:#{key}" } }

    it "offers a repository's pipeline folders to a user who can open that repository" do
      RepositoryMembership.find_or_create_by!(user: member, repository:) { |m| m.role = "read" }
      scope = sign_in_and_scope(member)

      row = resolve(scope, scoped_id.call(repository)).first
      expect(row).to include("id" => scoped_id.call(repository), "repositoryId" => repository.id,
        "url" => "/repositories/#{repository.id}/plugin/sdlc-pipeline?smart_folder_id=#{builtin_row('sdlc_pipeline', 'Mine').id}")
      expect(row["breadcrumbs"]).to include(repository.slug)
      expect(search(scope, "mine").pluck("id")).to include(scoped_id.call(repository))
    end

    it "never resolves a repository the user cannot open, or the unscoped identity" do
      RepositoryMembership.find_or_create_by!(user: member, repository:) { |m| m.role = "read" }
      scope = sign_in_and_scope(member)

      expect(resolve(scope, scoped_id.call(other))).to be_empty
      expect(resolve(scope, "folder:sdlc_pipeline:global:builtin:sdlc_pipeline_mine")).to be_empty
      expect(search(scope, "mine").pluck("id")).not_to include(scoped_id.call(other))
    end

    it "withdraws the folders once the user's access is revoked" do
      membership = RepositoryMembership.create!(user: member, repository:, role: "read")
      expect(resolve(sign_in_and_scope(member), scoped_id.call(repository))).not_to be_empty

      membership.destroy!
      expect(resolve(sign_in_and_scope(member), scoped_id.call(repository))).to be_empty
    end

    it "finds the folder of a repository named in the query beyond the first repositories considered" do
      stub_const("Navigation::SmartFolders::SCOPED_REPOSITORY_LIMIT", 2)
      repositories = Array.new(4) { Factories.repository }
      repositories.each { |repo| RepositoryMembership.create!(user: member, repository: repo, role: "read") }
      last = repositories.last
      scope = sign_in_and_scope(member)

      expect(search(scope, "mine #{last.slug}").pluck("id")).to include(scoped_id.call(last))
    end

    it "does not run repository tab providers for a query no scoped folder can answer" do
      RepositoryMembership.create!(user: member, repository:, role: "read")
      scope = sign_in_and_scope(member)
      expect(Repositories::PluginRepoTabsPayload).not_to receive(:plugin_tabs_for)

      search(scope, "blocked")
    end

    it "follows the plugin's own tab decision, also for an admin" do
      RepositoryMembership.create!(user: admin, repository:, role: "read")
      scope = sign_in_and_scope(admin)

      expect(resolve(scope, scoped_id.call(repository)).pluck("id")).to eq([ scoped_id.call(repository) ])
      expect(resolve(scope, scoped_id.call(other))).to be_empty
    end
  end

  describe "bounded work" do
    def query_count
      count = 0
      callback = ->(*, payload) { count += 1 if payload[:sql].match?(/FROM "smart_folders"|FROM `smart_folders`/) && !payload[:cached] }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        catalog = Navigation::Catalog.new(member)
        service = Navigation::Dispatch.new(catalog, {})
        service.search("core.folders", "blocked")
        service.resolve([ folder_id("job", "blocked") ])
      end
      count
    end

    it "runs the same number of queries however many personal folders exist" do
      sign_in_and_scope(member)
      member.smart_folders.create!(name: "One", kind: "user_defined", subject_type: "job", filter: { "and" => [] }, position: 0)
      few = query_count
      25.times do |index|
        member.smart_folders.create!(name: "Folder #{index}", kind: "user_defined", subject_type: "epic", filter: { "and" => [] }, position: index)
      end

      expect(query_count).to eq(few)
      expect(few).to be <= 10
    end

    it "bounds the personal matches returned for one search" do
      stub_const("Navigation::SmartFolders::PERSONAL_LIMIT", 3)
      5.times { |index| member.smart_folders.create!(name: "Shared #{index}", kind: "user_defined", subject_type: "job", filter: { "and" => [] }, position: index) }
      scope = sign_in_and_scope(member)

      expect(search(scope, "shared").size).to eq(3)
    end

    it "keeps an exact name when earlier-ordered looser matches fill the cap" do
      stub_const("Navigation::SmartFolders::PERSONAL_LIMIT", 3)
      4.times { |index| member.smart_folders.create!(name: "Needle view #{index}", kind: "user_defined", subject_type: "epic", filter: { "and" => [] }, position: index) }
      exact = member.smart_folders.create!(name: "Needle view", kind: "user_defined", subject_type: "job", filter: { "and" => [] }, position: 50)
      scope = sign_in_and_scope(member)

      expect(search(scope, "needle view").pluck("id")).to include("folder:job:global:personal:#{exact.id}")
    end

    it "finds and resolves a personal folder beyond the first PERSONAL_LIMIT of the list" do
      stub_const("Navigation::SmartFolders::PERSONAL_LIMIT", 3)
      3.times { |index| member.smart_folders.create!(name: "Early #{index}", kind: "user_defined", subject_type: "epic", filter: { "and" => [] }, position: index) }
      late = member.smart_folders.create!(name: "Needle view", kind: "user_defined", subject_type: "job", filter: { "and" => [] }, position: 50)
      scope = sign_in_and_scope(member)
      id = "folder:job:global:personal:#{late.id}"

      expect(search(scope, "needle view").pluck("id")).to eq([ id ])
      expect(resolve(scope, id).pluck("title")).to eq([ "Needle view" ])
    end
  end
end
