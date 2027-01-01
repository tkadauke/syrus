require "rails_helper"

# Contract fixtures for what a registration must produce in Go to…, and
# completeness checks that fail when a route, repository tab or smart folder
# subject is added without a catalog decision. See
# docs/engineering/conventions/plugins/navigation.md ("Contextual destinations").
RSpec.describe "Registered navigation destinations" do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }

  before do
    stub_const("Navigation::Catalog::CORE_METADATA_LIMIT", 5.0)
    stub_const("Navigation::Dispatch::PROVIDER_BUDGET", 5.0)
    stub_const("Navigation::Dispatch::BUDGET", 10.0)
  end

  after { Current.api_user = nil }

  def resolve(ids, account)
    Current.api_user = account
    Navigation::Dispatch.new(Navigation::Catalog.new(account), category: "navigation", limit: 40).resolve(ids).fetch(:targets)
  end

  def personal(subject, name, owner)
    owner.smart_folders.create!(subject_type: subject, kind: "user_defined", name:, filter: { "and" => [] })
  end

  def enabled(name)
    record = PluginRecord.find_by!(name:)
    previous = record.enabled?
    record.update!(enabled: true)
    yield
  ensure
    record&.update!(enabled: previous)
  end

  def everything_enabled
    previous = PluginRecord.pluck(:name, :enabled).to_h
    PluginRecord.find_each { |record| record.update!(enabled: true) }
    yield
  ensure
    previous&.each { |name, state| PluginRecord.find_by(name:)&.update!(enabled: state) }
  end

  # subject, plugin, who may open the global page, global path, repository path
  FOLDER_FIXTURES = [
    [ "agent_session", "agent_activity", :user, "/agent_activity", nil ],
    [ "agent_insight", "agent_insights", :admin, "/admin/insights", "/repositories/%<id>d/plugin/insights" ],
    [ "incident", "incidents", :user, "/incidents", nil ],
    [ "worker_timeline", "worker_timeline", :admin, "/worker_timeline", nil ],
    [ "sdlc_pipeline", "sdlc_pipeline", :user, nil, "/repositories/%<id>d/plugin/sdlc-pipeline" ]
  ].freeze

  FOLDER_FIXTURES.each do |subject, plugin, audience, global_path, repository_path|
    describe "#{subject} smart folders" do
      it "open on their registered page and repository tab, bound to the scope they were saved in" do
        enabled(plugin) do
          account = audience == :admin ? admin : user
          repository = Factories.repository(user: account)
          other = Factories.repository(user: account)
          folder = personal(subject, "Mine", account)
          ids = []
          expected = {}
          if global_path
            id = "folder:#{subject}:global:personal:#{folder.id}"
            ids << id
            expected[id] = "#{global_path}?smart_folder_id=#{folder.id}"
          end
          if repository_path
            [ repository, other ].each do |repo|
              id = "folder:#{subject}:repo.#{repo.id}:personal:#{folder.id}"
              ids << id
              expected[id] = "#{format(repository_path, id: repo.id)}?smart_folder_id=#{folder.id}"
            end
          end

          rows = resolve(ids, account)
          expect(rows.to_h { |row| [ row[:id], row[:url] ] }).to eq(expected)
          expect(rows.select { |row| row[:scope] != "global" }).to all(include(repositoryId: be_a(Integer), repository: be_a(String)))
        end
      end

      it "is not offered to an account that cannot open the registered page" do
        enabled(plugin) do
          next unless audience == :admin

          folder = personal(subject, "Mine", user)
          ids = [ "folder:#{subject}:global:personal:#{folder.id}" ]
          ids << "folder:#{subject}:repo.#{Factories.repository(user:).id}:personal:#{folder.id}" if repository_path
          expect(resolve(ids, user).pluck(:id)).to eq(ids.drop(global_path ? 1 : 0).select { |id| id.include?("repo.") })
        end
      end
    end
  end

  # Subjects covered by the shared Folders parents or by their own spec.
  COVERED_ELSEWHERE = %w[design_doc].freeze

  it "has a contract fixture for every registered plugin smart folder subject" do
    subjects = nil
    everything_enabled { subjects = SmartFolder.registered_subjects.keys }
    fixtures = FOLDER_FIXTURES.map(&:first)

    undecided = subjects - fixtures - COVERED_ELSEWHERE
    expect(undecided).to be_empty, "Smart folder subjects without a Go to… contract fixture: #{undecided.join(', ')}. " \
      "Add a row to FOLDER_FIXTURES showing where the subject opens, or explain it in COVERED_ELSEWHERE."
    expect(subjects).to include(*fixtures)
  end

  describe "repository pages" do
    let(:routes) { Rails.root.join("app/frontend/routes/App.tsx").read.scan(/\bpath: "(\/repositories\/:[^"]*)"/).flatten.uniq }

    # SPA routes under a repository that are not destinations of their own.
    REPOSITORY_NOT_DESTINATIONS = %w[
      /repositories/:repositoryId/skills/new
      /repositories/:repositoryId/memberships
      /repositories/:repositoryId/documents/:documentId
      /repositories/:repositoryId/plugin/*
      /repositories/new
      /repositories/:id/edit
      /repositories/:id
    ].freeze

    it "catalogues every fixed repository route the SPA registers" do
      fixed = routes - REPOSITORY_NOT_DESTINATIONS
      cataloged = Navigation::Contexts::REPOSITORY_VIEWS.map { |view| "/repositories/:repositoryId#{view.suffix}" }

      expect(fixed).to match_array(cataloged - [ "/repositories/:repositoryId/edit" ])
    end

    it "catalogues the repository edit page, the repository itself and the plugin tab route" do
      expect(routes).to include("/repositories/:id", "/repositories/:id/edit", "/repositories/:repositoryId/plugin/*")
      Factories.repository(user:)
      routes = nil
      everything_enabled { routes = Navigation::Contexts.routes(user) }
      # Open-ended placeholders cover every depth a registered tab or child uses.
      expect(routes).to include("/repositories/:id", "/repositories/:id/edit", "/repositories/:id/:id", "/repositories/:id/:id/:id")
    end

    it "catalogues the tabs core builds for every repository" do
      repository = Factories.repository(user:)
      core = Repositories::PluginRepoTabsPayload.core_tabs_for(repository).pluck(:path)
      built = Navigation::Contexts::REPOSITORY_VIEWS.reject(&:admin).map { |view| "/repositories/#{repository.id}#{view.suffix}" }

      expect(core - [ "/repositories/#{repository.id}" ]).to match_array(built)
    end

    it "reaches every enabled repo_page_tabs registration through the same payload the page renders" do
      repository = Factories.repository(user:)
      tabs = Repositories::PluginRepoTabsPayload.plugin_tabs_for(repository:, user:)
      Current.api_user = user
      dispatch = Navigation::Dispatch.new(Navigation::Catalog.new(user), category: "navigation", limit: 40, repositoryId: repository.id)

      expect(tabs).not_to be_empty
      tabs.each do |tab|
        found = dispatch.search("core.contexts", "#{tab[:label]} #{repository.name}").fetch(:targets).pluck(:url)
        expect(found).to include(tab[:path]), "#{tab[:id]} (#{tab[:path]}) is not reachable from Go to…"
      end
    end
  end

  describe "Job pages" do
    # Job detail tabs a plugin or an administrator-only permission owns are
    # reached through the Job itself, never listed as stable destinations.
    JOB_TABS_NOT_LISTED = %w[summary timeline].freeze

    it "catalogues every core Job tab with a stable URL" do
      tabs = Rails.root.join("app/frontend/routes/jobDetail/queryKeys.ts").read[/CORE_JOB_TABS = \[(.*?)\]/m, 1].scan(/"(\w+)"/).flatten
      listed = Navigation::Contexts::JOB_VIEWS.map { |view| view.query || view.key }

      expect(listed).to match_array(tabs - JOB_TABS_NOT_LISTED)
    end
  end
end
