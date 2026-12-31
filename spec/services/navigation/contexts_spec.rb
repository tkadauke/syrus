require "rails_helper"

RSpec.describe Navigation::Contexts do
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

  def dispatch(account = user, **params)
    Current.api_user = account
    Navigation::Dispatch.new(Navigation::Catalog.new(account), { category: "navigation", limit: 40 }.merge(params))
  end

  def search(query, account = user, **params)
    dispatch(account, **params).search("core.contexts", query).fetch(:targets)
  end

  def resolve(ids, account = user, **params) = dispatch(account, **params).resolve(ids).fetch(:targets)

  def with_plugin(name, enabled)
    record = PluginRecord.find_by!(name:)
    previous = record.enabled?
    record.update!(enabled:)
    yield
  ensure
    record&.update!(enabled: previous)
  end

  def view_id(key, repository) = "page:core.repository.#{key}:repository.#{repository.id}"

  describe "repository pages" do
    let!(:first) { Factories.repository(user:, name: "alpha") }
    let!(:second) { Factories.repository(user:, name: "beta") }

    it "keeps equal view names in different repositories distinct and prefers the current one" do
      ids = search("documents").pluck(:id)
      expect(ids).to contain_exactly(view_id("documents", first), view_id("documents", second))

      preferred = search("documents", repositoryId: second.id)
      expect(preferred.first).to include(id: view_id("documents", second), url: "/repositories/#{second.id}/documents",
        breadcrumbs: [ "Repositories", second.slug ], repositoryId: second.id, scope: "repository.#{second.id}")
      expect(preferred.pluck(:id)).to match_array(ids)
    end

    it "narrows a view to the repository named in the query" do
      expect(search("documents alpha")).to contain_exactly(include(id: view_id("documents", first)))
      expect(search("alpha")).to be_empty
      expect(dispatch.search("core.repositories", "alpha").fetch(:targets)).to contain_exactly(
        include(id: "repository:#{first.id}", category: "navigation")
      )
    end

    it "resolves a saved destination against its own repository whatever the current context" do
      saved = view_id("documents", first)
      expect(resolve([ saved ], repositoryId: second.id)).to contain_exactly(
        include(id: saved, url: "/repositories/#{first.id}/documents", repository: first.slug)
      )
      expect(resolve([ "repository:#{second.id}" ], repositoryId: first.id)).to contain_exactly(
        include(url: "/repositories/#{second.id}", title: second.slug, category: "navigation")
      )
    end

    it "withdraws destinations whose parent is missing or inaccessible" do
      stranger = Factories.repository(user: admin)
      ids = [ "repository:#{stranger.id}", view_id("documents", stranger), "repository:99999999", view_id("documents", first) ]
      expect(resolve(ids).pluck(:id)).to eq([ view_id("documents", first) ])

      saved = view_id("documents", second)
      second.destroy!
      expect(resolve([ saved ])).to be_empty
      expect(search("documents").pluck(:id)).to eq([ view_id("documents", first) ])
    end

    it "offers repository settings only to repository administrators" do
      member = Factories.user(admin: false)
      first.repository_memberships.create!(user: member, role: "read")
      id = view_id("settings", first)

      expect(resolve([ id ], member)).to be_empty
      expect(search("repository settings", member)).to be_empty
      # `first` is owned by `user`; the global administrator holds no grant on it.
      expect(resolve([ id ], admin)).to be_empty
      expect(search("repository settings", admin)).to be_empty

      first.repository_memberships.create!(user: admin, role: "write")
      expect(resolve([ id ], admin)).to contain_exactly(include(id:, url: "/repositories/#{first.id}/edit"))
      expect(search("repository settings", admin).pluck(:id)).to include(id)
    end

    it "offers the repository root and core views to a global administrator only once they hold a grant" do
      owner = Factories.user(admin: false)
      foreign = Factories.repository(user: owner, name: "foreign")
      ids = [ "repository:#{foreign.id}", view_id("documents", foreign), view_id("settings", foreign) ]

      expect(resolve(ids, admin)).to be_empty
      expect(dispatch(admin).search("core.repositories", "foreign").fetch(:targets).pluck(:id)).not_to include("repository:#{foreign.id}")
      expect(search("documents", admin).pluck(:id)).not_to include(view_id("documents", foreign))

      foreign.repository_memberships.create!(user: admin, role: "write")
      expect(resolve(ids, admin).pluck(:id)).to match_array(ids)
      expect(dispatch(admin).search("core.repositories", "foreign").fetch(:targets).pluck(:id)).to include("repository:#{foreign.id}")
    end

    it "never returns another account's repositories" do
      outsider = Factories.user(admin: false)
      expect(search("documents", outsider)).to be_empty
      expect(resolve([ view_id("documents", first), "repository:#{first.id}" ], outsider)).to be_empty
    end
  end

  describe "registered repository tabs" do
    let!(:first) { Factories.repository(user:, name: "alpha") }
    let!(:second) { Factories.repository(user:, name: "beta") }

    def tab_id(repository) = "page:core.repository_tab:repository.#{repository.id}.sdlc_pipeline.repository"

    it "binds a plugin tab to its repository and follows the plugin's enablement" do
      with_plugin("sdlc_pipeline", true) do
        expect(search("pipeline", repositoryId: first.id).first).to include(
          id: tab_id(first), url: "/repositories/#{first.id}/plugin/sdlc-pipeline", parentId: "repository:#{first.id}",
          breadcrumbs: [ "Repositories", first.slug ]
        )
        expect(resolve([ tab_id(second), tab_id(first) ], repositoryId: first.id).pluck(:id)).to eq([ tab_id(second), tab_id(first) ])
        expect(search("pipeline beta").pluck(:id)).to eq([ tab_id(second) ])
      end

      with_plugin("sdlc_pipeline", false) do
        expect(resolve([ tab_id(first) ])).to be_empty
        expect(search("pipeline")).to be_empty
      end
    end

    it "does not resolve a tab for a repository the user cannot open" do
      stranger = Factories.repository(user: admin)
      with_plugin("sdlc_pipeline", true) do
        expect(resolve([ tab_id(stranger) ])).to be_empty
      end
    end

    it "offers a plugin tab to a global administrator only once they hold a grant on the repository" do
      owner = Factories.user(admin: false)
      foreign = Factories.repository(user: owner, name: "foreign")
      with_plugin("sdlc_pipeline", true) do
        expect(search("pipeline", admin).pluck(:id)).not_to include(tab_id(foreign))
        expect(resolve([ tab_id(foreign) ], admin)).to be_empty

        foreign.repository_memberships.create!(user: admin, role: "read")
        expect(search("pipeline", admin).pluck(:id)).to include(tab_id(foreign))
        expect(resolve([ tab_id(foreign) ], admin).pluck(:id)).to eq([ tab_id(foreign) ])
      end
    end

    def register_tabs(plugin, provider)
      allow(Syrus::Plugin::Surface).to receive(:contributions).and_call_original
      allow(Syrus::Plugin::Surface).to receive(:contributions).with(:repo_page_tabs).and_return([ provider ])
      allow(Syrus::PluginRegistry).to receive(:plugin_name_for).and_call_original
      allow(Syrus::PluginRegistry).to receive(:plugin_name_for).with(provider).and_return(plugin)
    end

    it "emits only nested views the tab itself declares in its paths and drops unusable ones" do
      provider = Class.new do
        include Syrus::Host::RepoPageTab

        def self.repo_page_tabs(repository:, user:)
          path = "/repositories/#{repository.id}/plugin/library"
          [ { id: "library.shelf", label: "Shelf", path:, paths: [ path, "#{path}/recent" ], component: "library/Shelf", order: 5,
              navigation: { aliasKeys: [], children: [
                { id: "recent", labelKey: "library:recent", path: "#{path}/recent" },
                { id: "unregistered", labelKey: "library:unregistered", path: "#{path}/unregistered" },
                { id: "elsewhere", labelKey: "library:elsewhere", path: "/repositories/1/plugin/library/elsewhere" }
              ] } },
            { id: "library.foreign", label: "Foreign", path: "/repositories/#{repository.id + 1}/plugin/library", order: 6 } ]
        end
      end
      register_tabs("library", provider)
      allow(Navigation::FrontendText).to receive(:t).and_call_original
      { "library:recent" => "Recent", "library:unregistered" => "Unregistered", "library:elsewhere" => "Elsewhere" }
        .each { |ref, text| allow(Navigation::FrontendText).to receive(:t).with(ref, plugin: "library").and_return(text) }

      shelf = "page:core.repository_tab:repository.#{first.id}.library.shelf"
      expect(search("shelf").pluck(:id)).to contain_exactly(shelf, "page:core.repository_tab:repository.#{second.id}.library.shelf")
      expect(search("foreign")).to be_empty
      expect(search("recent beta")).to contain_exactly(
        include(id: "#{shelf.sub(first.id.to_s, second.id.to_s)}.recent", url: "/repositories/#{second.id}/plugin/library/recent",
          parentId: "page:core.repository_tab:repository.#{second.id}.library.shelf")
      )
      expect(search("unregistered")).to be_empty
      expect(search("elsewhere")).to be_empty
    end

    it "opens a registered tab whose route lives outside /plugin/ and follows its enablement" do
      provider = Class.new do
        include Syrus::Host::RepoPageTab

        def self.repo_page_tabs(repository:, user:)
          path = "/repositories/#{repository.id}/ledger"
          [ { id: "ledger.repository", label: "Ledger", path:, paths: [ path, "#{path}/new" ], component: "ledger/Ledger", order: 6 } ]
        end
      end
      register_tabs("ledger", provider)

      expect(search("ledger", repositoryId: first.id).first).to include(
        id: "page:core.repository_tab:repository.#{first.id}.ledger.repository", url: "/repositories/#{first.id}/ledger"
      )
      expect(resolve([ "page:core.repository_tab:repository.#{second.id}.ledger.repository" ]).pluck(:url))
        .to eq([ "/repositories/#{second.id}/ledger" ])

      allow(Syrus::Plugin::Surface).to receive(:contributions).with(:repo_page_tabs).and_return([])
      expect(search("ledger")).to be_empty
    end

    it "opens a tab that only the fourth repository shows, in search and on resolve" do
      repositories = Array.new(4) { |index| Factories.repository(user:, name: "quad#{index}") }
      fourth = repositories.last
      provider = Class.new do
        include Syrus::Host::RepoPageTab

        define_singleton_method(:repo_page_tabs) do |repository:, user:|
          next [] unless repository.id == fourth.id

          path = "/repositories/#{repository.id}/vault"
          [ { id: "vault.repository", label: "Vault", path:, paths: [ path ], component: "vault/Vault", order: 6 } ]
        end
      end
      register_tabs("vault", provider)
      id = "page:core.repository_tab:repository.#{fourth.id}.vault.repository"

      expect(search("vault")).to contain_exactly(include(id:, url: "/repositories/#{fourth.id}/vault"))
      expect(resolve([ id ]).pluck(:url)).to eq([ "/repositories/#{fourth.id}/vault" ])
    end

    it "returns the hits found before the deadline instead of discarding them" do
      repositories = Array.new(3) { |index| Factories.repository(user:, name: "late#{index}") }
      clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      provider = Class.new do
        include Syrus::Host::RepoPageTab

        define_singleton_method(:repo_page_tabs) do |repository:, user:, navigation: false|
          path = "/repositories/#{repository.id}/slow"
          [ { id: "slow.repository", label: "Slow", path:, paths: [ path ], component: "slow/Slow", order: 6 } ]
        end
      end
      register_tabs("slow", provider)
      context = Navigation::Dispatch::Context.new(user:, repository_ids: repositories.map(&:id), repository_id: nil, page: nil,
        category: "navigation", limit: 40, deadline: clock + 60, report_failure: -> {})
      expect(described_class.search("slow", context).size).to eq(3)

      expired = context.with(deadline: clock - 1)
      expect(described_class.search("slow", expired)).to eq([])
    end

    it "does not surface restricted core pages through nested views and keeps them out for read-only members" do
      reader = Factories.user(admin: false)
      first.repository_memberships.create!(user: reader, role: "read")
      provider = Class.new do
        include Syrus::Host::RepoPageTab

        def self.repo_page_tabs(repository:, user:)
          path = "/repositories/#{repository.id}/plugin/shelf"
          edit = "/repositories/#{repository.id}/edit"
          [ { id: "shelf.repository", label: "Shelf", path:, paths: [ path, edit, "#{path}/ok" ], component: "shelf/Shelf", order: 5,
              navigation: { children: [ { id: "tuning", labelKey: "shelf:tuning", path: edit },
                                        { id: "ok", labelKey: "shelf:ok", path: "#{path}/ok" } ] } },
            { id: "shelf.hijack", label: "Hijack", path: edit, paths: [ edit ], component: "shelf/Shelf", order: 6 } ]
        end
      end
      register_tabs("shelf", provider)
      allow(Navigation::FrontendText).to receive(:t).and_call_original
      allow(Navigation::FrontendText).to receive(:t).with("shelf:tuning", plugin: "shelf").and_return("Tuning")
      allow(Navigation::FrontendText).to receive(:t).with("shelf:ok", plugin: "shelf").and_return("Fine")

      expect(search("tuning", reader)).to be_empty
      expect(search("hijack", reader)).to be_empty
      expect(resolve([ "page:core.repository_tab:repository.#{first.id}.shelf.repository.tuning" ], reader)).to be_empty
      expect(search("fine alpha", reader).pluck(:url)).to eq([ "/repositories/#{first.id}/plugin/shelf/ok" ])
    end

    it "does not offer a tab path the registration does not declare" do
      provider = Class.new do
        include Syrus::Host::RepoPageTab

        def self.repo_page_tabs(repository:, user:)
          [ { id: "ghost.repository", label: "Ghost", path: "/repositories/#{repository.id}/plugin/ghost",
              paths: [ "/repositories/#{repository.id}/plugin/other" ], component: "ghost/Ghost", order: 6 } ]
        end
      end
      register_tabs("ghost", provider)

      expect(search("ghost")).to be_empty
    end
  end

  describe "search across many repositories" do
    it "finds a registered tab in every accessible repository, beyond a dozen" do
      repositories = Array.new(14) { |index| Factories.repository(user:, name: "repo#{index}") }
      with_plugin("sdlc_pipeline", true) do
        expect(search("pipeline").pluck(:id)).to match_array(
          repositories.map { |repo| "page:core.repository_tab:repository.#{repo.id}.sdlc_pipeline.repository" }
        )
      end
    end

    it "lists real tab providers without per-repository queries" do
      member = Factories.user(admin: false)
      batch = 0
      add = lambda do |count|
        batch += 1
        Array.new(count) { |index| Factories.repository(user: admin, name: "pg#{batch}x#{index}").tap { |repo| repo.repository_memberships.create!(user: member, role: "read") } }
      end
      count_queries = lambda do
        queries = 0
        counter = ->(*, payload) { queries += 1 unless payload[:name] == "SCHEMA" || payload[:cached] }
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { search("pipeline", member) }
        queries
      end
      %w[sdlc_pipeline design_docs agent_insights incidents git_history].each { |name| PluginRecord.find_by(name:)&.update!(enabled: true) }
      add.call(3)
      few = count_queries.call
      added = add.call(10)
      expect(count_queries.call).to be <= few + 4
      expect(search("pipeline", member, limit: 100).size).to be >= added.size
    end

    it "checks repository administration in a bounded number of queries" do
      # Plugin tab providers query per repository by design; isolate the admin check.
      allow(Syrus::Plugin::Surface).to receive(:contributions).and_call_original
      allow(Syrus::Plugin::Surface).to receive(:contributions).with(:repo_page_tabs).and_return([])
      batch = 0
      repositories = ->(count) { batch += 1; Array.new(count) { |index| Factories.repository(user: admin, name: "set#{batch}x#{index}") } }
      member = Factories.user(admin: false)
      count_queries = lambda do
        queries = 0
        counter = ->(*, payload) { queries += 1 unless payload[:name] == "SCHEMA" || payload[:cached] }
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { search("repository settings", member) }
        queries
      end
      repositories.call(3).each { |repo| repo.repository_memberships.create!(user: member, role: "admin") }
      few = count_queries.call
      repositories.call(8).each { |repo| repo.repository_memberships.create!(user: member, role: "admin") }

      expect(count_queries.call).to be <= few + 2
    end
  end

  describe "Job views" do
    let(:repository) { Factories.repository(user:, name: "gamma") }
    let!(:job) { Factories.job_record(repository:, user:) }

    def job_view(key, record = job) = "page:core.job.#{key}:job.#{record.id}"

    it "finds the Runs of the Job a query names and resolves them for visible Jobs only" do
      expect(search("job #{job.id} runs").first).to include(
        id: job_view("workflows"), url: "/jobs/#{job.id}?tab=workflows", slug: "JOB-#{job.id}",
        breadcrumbs: [ repository.slug, "JOB-#{job.id}" ]
      )
      expect(search("JOB-#{job.id}").pluck(:id)).to include(job_view("workflows"), job_view("source"))
      expect(resolve([ job_view("source") ])).to contain_exactly(include(url: "/jobs/#{job.id}/source"))

      stranger = Factories.user(admin: false)
      expect(search("job #{job.id} runs", stranger)).to be_empty
      expect(resolve([ job_view("workflows") ], stranger)).to be_empty
    end

    it "uses the current Job page only as a hint for view names" do
      other = Factories.job_record(repository:, user:)
      page = "/jobs/#{other.id}"

      expect(search("runs", page:).pluck(:id)).to eq([ job_view("workflows", other) ])
      expect(search("runs")).to be_empty
      expect(search("job #{job.id} runs", page:).first[:id]).to eq(job_view("workflows"))
      expect(resolve([ job_view("workflows") ], page:).pluck(:id)).to eq([ job_view("workflows") ])
    end

    it "hides the review view for investigation Jobs" do
      allow_any_instance_of(Job).to receive(:investigation?).and_return(true)

      expect(resolve([ job_view("review"), job_view("workflows") ]).pluck(:id)).to eq([ job_view("workflows") ])
    end

    it "disappears with the Job" do
      saved = job_view("workflows")
      job.destroy!

      expect(resolve([ saved ])).to be_empty
    end
  end

  it "declares only routes the catalog accepts and namespaces it uniquely owns" do
    descriptor = described_class.navigation
    expect(descriptor[:routes]).to all(satisfy { |route| Navigation::Target.safe_template?(route) })
    expect(Navigation::Catalog.new(user).entries.map(&:id)).to include("core.contexts")
    owners = Navigation::Catalog.new(user).entries.flat_map { |entry| entry.namespaces.map { |namespace| [ namespace, entry.id ] } }
    expect(owners.group_by(&:first).select { |_, rows| rows.size > 1 }).to be_empty
  end
end
