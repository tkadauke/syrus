require "rails_helper"

RSpec.describe "Navigation pages catalog", type: :request do
  # The first account becomes the admin, so create it before the member.
  let!(:admin) { Factories.user(global_role: "admin") }
  let(:member) { Factories.user(global_role: "user") }

  # Cold-process page scans can exceed the production allowance; this spec is
  # about authorization, not latency (the provider budgets are stubbed for loaded graders).
  before do
    stub_const("Navigation::Catalog::CORE_METADATA_LIMIT", 5.0)
    stub_const("Navigation::Catalog::METADATA_BUDGET", 5.0)
    stub_const("Navigation::Catalog::PROVIDER_METADATA_LIMIT", 5.0)
    stub_const("Navigation::Dispatch::PROVIDER_BUDGET", 5.0)
    stub_const("Navigation::Dispatch::BUDGET", 10.0)
  end

  def sign_in_and_scope(user)
    sign_in_as(user)
    get api_v1_app_bootstrap_path
    response.parsed_body.fetch("go_to").fetch("scope")
  end

  # Returns targets for one request. Searching and resolving share the catalog.
  def targets(action, scope, **params)
    ids = params[:ids]
    return ids.each_slice(40).flat_map { |slice| targets(action, scope, **params, ids: slice) } if ids && ids.size > 40

    post "/api/v1/app/navigation/#{action}", params: { scope:, limit: 40 }.merge(params), as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("targets")
  end

  def search(scope, query) = targets(:search, scope, provider: "core.pages", query:)
  def core_id(key) = "page:core.#{key}:global"

  def catalog_paths(user)
    Navigation::CorePages.visible_to(user).map(&:path)
  end

  it "shows the Dashboard parent once for the Jobs page" do
    rows = targets(:resolve, sign_in_and_scope(member), ids: [ core_id("dashboard.jobs") ])
    expect(rows).to contain_exactly(include("breadcrumbs" => [ "Dashboard" ]))
  end

  it "registers once as a core provider in the navigation category" do
    scope = sign_in_and_scope(admin)

    provider = response.parsed_body.dig("go_to", "providers").find { |entry| entry["id"] == "core.pages" }
    expect(provider).to include("categories" => include("navigation"), "plugin" => "core")
    expect(scope).to be_present
  end

  it "locates the admin queue from 'background jobs' and the review page from 'review'" do
    scope = sign_in_and_scope(admin)

    expect(search(scope, "background jobs").pluck("id")).to include(core_id("admin_queue"))
    review = search(scope, "review").find { |target| target["url"] == "/review" }
    expect(review).to include("owner" => "core.pages", "category" => "navigation")
    expect(search(scope, "failed background jobs").first).to include("id" => core_id("admin_queue_failed"))
  end

  it "enriches core destinations and reloads them from a saved id alone" do
    scope = sign_in_and_scope(admin)

    row = targets(:resolve, scope, ids: [ core_id("admin_queue"), "page:core.admin_queue:global", "bogus" ], url: "//evil", title: "x").first
    expect(row).to include("id" => core_id("admin_queue"), "url" => "/admin/queue", "title" => "Queue",
      "description" => be_present, "icon" => "server", "breadcrumbs" => [ "Admin", "Operations" ])
    expect(row["aliases"]).to include("background jobs")
  end

  it "resolves a mixed batch in input order and skips unknown ids" do
    scope = sign_in_and_scope(admin)
    ids = [ core_id("settings_preferences"), "page:core.nope:global", core_id("dashboard.jobs"), core_id("admin_stuck") ]

    expect(targets(:resolve, scope, ids:).pluck("id")).to eq(ids.values_at(0, 2, 3))
  end

  it "puts every stable id and canonical path in one namespace without duplicates" do
    definitions = Navigation::CorePages::DEFINITIONS

    expect(definitions.map(&:key)).to eq(definitions.map(&:key).uniq)
    expect(definitions.map(&:path)).to eq(definitions.map(&:path).uniq)
    expect(definitions).to all(satisfy { |definition| Navigation::Target.safe_path?(definition.path) })
    expect(definitions.map(&:id)).to all(match(Navigation::Catalog::PART.then { /\Apage:core\.[A-Za-z0-9_.-]+:global\z/ }))
  end

  it "has a title, description, aliases and breadcrumb group in every locale" do
    %w[en de la].each do |locale|
      I18n.with_locale(locale) do
        Navigation::CorePages::DEFINITIONS.each do |definition|
          expect(definition.title).to be_present
          expect(definition.description).to be_present
          expect(definition.aliases).not_to be_empty
          expect(I18n.t("navigation.groups.#{definition.group}", raise: true)).to be_present
        end
      end
    end
  end

  it "localizes the title for the user's locale" do
    admin.update!(locale: "de")
    scope = sign_in_and_scope(admin)

    expect(targets(:resolve, scope, ids: [ core_id("admin_queue") ]).first).to include("title" => "Warteschlange")
  end

  describe "authorization" do
    it "never returns or resolves admin destinations for a non-admin" do
      scope = sign_in_and_scope(member)
      admin_ids = Navigation::CorePages::DEFINITIONS.select(&:admin?).map(&:id)

      expect(targets(:resolve, scope, ids: admin_ids)).to be_empty
      expect(search(scope, "background jobs")).to be_empty
      expect(search(scope, "users").pluck("url")).not_to include("/admin/users")
      expect(targets(:resolve, scope, ids: [ core_id("settings_credentials") ]).pluck("url")).to eq([ "/credentials" ])
    end

    it "offers admin destinations to an admin" do
      scope = sign_in_and_scope(admin)
      ids = Navigation::CorePages::DEFINITIONS.select(&:admin?).map(&:id)

      expect(targets(:resolve, scope, ids:).pluck("id")).to eq(ids)
    end

    it "includes destinations the user has hidden from their sidebar" do
      member.update_sidebar_nav_hidden!(%w[repositories])
      scope = sign_in_and_scope(member)

      expect(targets(:resolve, scope, ids: [ core_id("repositories") ]).pluck("url")).to eq([ "/repositories" ])
    end

    it "points the profile destination at the signed-in user only" do
      scope = sign_in_and_scope(member)

      expect(targets(:resolve, scope, ids: [ core_id("profile") ], url: "/profiles/999").pluck("url")).to eq([ "/profiles/#{member.id}" ])
    end
  end

  describe "bootstrap descriptor" do
    def descriptor(user)
      sign_in_as(user)
      get api_v1_app_bootstrap_path
      response.parsed_body.dig("go_to", "providers").find { |entry| entry["id"] == "core.pages" }
    end

    it "declares only the namespaces and routes the member may open" do
      forbidden = Navigation::CorePages::DEFINITIONS.select(&:admin?)
      provider = descriptor(member)

      expect(provider["owns"]).not_to include(*forbidden.map { |definition| "page:core.#{definition.key}" })
      expect(provider["routes"]).not_to include(*forbidden.map(&:path))
      expect(provider["routes"]).to include("/dashboard", "/credentials")
      expect(provider["routes"].grep(%r{\A/admin})).to be_empty
    end

    it "declares admin routes to an admin" do
      expect(descriptor(admin)["routes"]).to include("/admin/queue", "/admin/queue/failed")
    end
  end

  describe "plugin registration identities" do
    def admin_page_paths = Syrus::Plugin::Surface.contributions(:admin_pages).flat_map { |p| Array(p.admin_pages) }.map { |page| page[:path] }

    it "keeps one destination per path and a unique stable id for every plugin page" do
      pages = Navigation::PluginPages.all

      expect(pages.map(&:key)).to eq(pages.map(&:key).uniq)
      expect(pages.map(&:path)).to eq(pages.map(&:path).uniq)
    end

    it "offers every admin-registered page to an admin, even when a sidebar page shares its id" do
      scope = sign_in_and_scope(admin)
      offered = targets(:resolve, scope, ids: Navigation::Pages.rows(admin).map(&:id)).pluck("url")

      expect(offered).to include(*admin_page_paths.select { |path| Navigation::Target.safe_path?(path) })
    end

    it "offers Plugin Services once from its enabled registration, in the registered group" do
      plugin = PluginRecord.find_or_create_by!(name: "plugin_runtime")
      plugin.update!(enabled: true)
      scope = sign_in_and_scope(admin)

      hits = search(scope, "plugin services").select { |target| target["url"] == "/admin/plugin_services" }
      expect(hits.size).to eq(1)
      expect(hits.first["id"]).to start_with("page:core.plugin:")
      expect(hits.first["breadcrumbs"]).to eq([ I18n.t("navigation.groups.admin"), I18n.t("navigation.groups.admin_observability") ])
      grouped = search(scope, "observability plugin services").pluck("url")
      expect(grouped).to include("/admin/plugin_services")
      expect(Navigation::Pages.navigation_for(admin)[:routes]).to include("/admin/plugin_services")
    ensure
      plugin&.update!(enabled: false)
    end

    it "withdraws Plugin Services everywhere once Plugin Runtime is disabled" do
      plugin = PluginRecord.find_or_create_by!(name: "plugin_runtime")
      plugin.update!(enabled: true)
      id = Navigation::Pages.rows(admin).find { |row| row.url == "/admin/plugin_services" }&.id
      expect(id).to be_present

      plugin.update!(enabled: false)
      scope = sign_in_and_scope(admin)
      expect(Navigation::Pages.rows(admin).map(&:url)).not_to include("/admin/plugin_services")
      expect(targets(:resolve, scope, ids: [ id ])).to be_empty
      expect(search(scope, "plugin services").pluck("url")).not_to include("/admin/plugin_services")
      expect(Navigation::Pages.navigation_for(admin)[:routes]).not_to include("/admin/plugin_services")
    ensure
      plugin&.update!(enabled: false)
    end

    it "lists every destination once" do
      urls = Navigation::Pages.rows(admin).map(&:url)

      expect(urls).to eq(urls.uniq)
    end

    it "gives an admin-surface page an identity distinct from a sidebar page with the same registration id" do
      sidebar = { id: "dup.index", label: "Sidebar", path: "/dup", component: "dup/Page" }
      admin_page = { id: "dup.index", label: "Admin", path: "/admin/dup", component: "dup/Page" }
      provider = Class.new do
        define_singleton_method(:sidebar_pages) { [ sidebar ] }
        define_singleton_method(:admin_pages) { [ admin_page ] }
      end
      allow(Syrus::Plugin::Surface).to receive(:contributions).and_call_original
      allow(Syrus::Plugin::Surface).to receive(:contributions).with(:sidebar_pages).and_return([ provider ])
      allow(Syrus::Plugin::Surface).to receive(:contributions).with(:admin_pages).and_return([ provider ])

      pages = Navigation::PluginPages.all
      expect(pages.map(&:path)).to contain_exactly("/dup", "/admin/dup")
      expect(pages.map(&:key).uniq.size).to eq(2)
    end
  end

  describe "profile destination" do
    it "is withheld when no plugin declares the profile detail route" do
      allow(Navigation::PluginPages).to receive(:all).and_return([])
      scope = sign_in_and_scope(member)

      expect(targets(:resolve, scope, ids: [ core_id("profile") ])).to be_empty
      expect(Navigation::Pages.navigation_for(member)[:routes]).not_to include("/profiles/#{member.id}")
    end

    it "asks the registration about the concrete profile URL, not its index path" do
      allow(Syrus::Plugin::Surface).to receive(:contributions).and_call_original
      hook = ->(path) { path == "/profiles" }
      provider = Class.new do
        define_singleton_method(:sidebar_pages) do
          [ { id: "dir.index", label: "Team", path: "/profiles", paths: [ "/profiles", "/profiles/:id" ],
              component: "dir/Page", authorize_path: hook } ]
        end
      end
      allow(Syrus::Plugin::Surface).to receive(:contributions).with(:sidebar_pages).and_return([ provider ])
      scope = sign_in_and_scope(member)

      expect(Navigation::Pages.rows(member).map(&:url)).to include("/profiles")
      expect(Navigation::Pages.rows(member).map(&:url)).not_to include("/profiles/#{member.id}")
      expect(targets(:resolve, scope, ids: [ core_id("profile") ])).to be_empty
      expect(Navigation::Pages.navigation_for(member)[:routes]).not_to include("/profiles/#{member.id}")
    end

    it "is withheld once the plugin that serves it is disabled" do
      plugin = PluginRecord.find_by!(name: "team_directory")
      expect(Navigation::Pages.rows(member).map(&:url)).to include("/profiles/#{member.id}")

      plugin.update!(enabled: false)
      expect(Navigation::Pages.rows(member).map(&:url)).not_to include("/profiles/#{member.id}")
    ensure
      plugin&.update!(enabled: true)
    end
  end

  describe "registration enrichment" do
    it "resolves localized label keys from the plugin's own locale files" do
      member # the directory only registers once the instance has two people
      page = Navigation::PluginPages.all.find { |entry| entry.label_key == "team_directory:nav_team" }
      expect(page).to be_present

      expect(Navigation::Pages.title_for(page)).to eq("Team")
      expect(Navigation::FrontendText.t("team_directory:profiles.team_directory", plugin: "team_directory")).to eq("Team directory")
      expect(Navigation::FrontendText.t("team_directory:missing.key", plugin: "team_directory")).to be_nil
      expect(Navigation::FrontendText.t("not a reference")).to be_nil
    end

    it "uses navigation hash aliases, descriptions, icon and children, and never invents titles" do
      Dir.mktmpdir do |dir|
        locale = Pathname(dir).join("app/frontend/i18n/locales/en")
        locale.mkpath
        locale.join("shelf.json").write({ title: "Shelf", reading: "reading list", about: "Browse books", child: "Shelves" }.to_json)
        record = Struct.new(:name, :plugin_root).new("shelf", dir)
        allow(Syrus::PluginRegistry).to receive(:all_plugins).and_return([ record ])
        Navigation::FrontendText.instance_variable_set(:@plugin_roots, nil)
        provider = Class.new do
          define_singleton_method(:sidebar_pages) do
            [ { id: "books", label: "Legacy", label_key: "shelf:title", path: "/books", component: "shelf/Books",
                navigation: { aliasKeys: [ "shelf:reading" ], descriptionKey: "shelf:about", icon: "document",
                  children: [ { id: "shelves", path: "/books/shelves", labelKey: "shelf:child" },
                              { id: "ghost", path: "/books/ghost", labelKey: "shelf:absent" } ] } } ]
          end
        end
        allow(Syrus::PluginRegistry).to receive(:plugin_name_for).and_call_original
        allow(Syrus::PluginRegistry).to receive(:plugin_name_for).with(provider).and_return("shelf")
        allow(Syrus::Plugin::Surface).to receive(:contributions).and_call_original
        allow(Syrus::Plugin::Surface).to receive(:contributions).with(:sidebar_pages).and_return([ provider ])
        allow(Syrus::Plugin::Surface).to receive(:contributions).with(:admin_pages).and_return([])

        rows = Navigation::Pages.rows(member).select { |row| row.url.start_with?("/books") }
        expect(rows.map(&:url)).to eq(%w[/books /books/shelves])
        expect(rows.first).to have_attributes(title: "Shelf", aliases: [ "reading list" ], description: "Browse books", icon: "document")
        expect(rows.last).to have_attributes(title: "Shelves", parent_id: rows.first.id)
      ensure
        Navigation::FrontendText.instance_variable_set(:@plugin_roots, nil)
      end
    end

    it "keeps a page's id when its route is renamed" do
      page = ->(path) { { id: "books", label: "Books", path:, component: "shelf/Books" } }
      provider = Class.new { define_singleton_method(:sidebar_pages) { [ page.call(@path) ] } }
      ids = %w[/books /library].map do |path|
        provider.instance_variable_set(:@path, path)
        allow(Syrus::Plugin::Surface).to receive(:contributions).and_call_original
        allow(Syrus::Plugin::Surface).to receive(:contributions).with(:sidebar_pages).and_return([ provider ])
        Navigation::PluginPages.all.find { |entry| entry.path == path }.then { |entry| Navigation::PluginPages.id(entry) }
      end

      expect(ids.uniq.size).to eq(1)
    end
  end

  describe "feature flags" do
    it "hides the admin Features page until the instance declares features" do
      allow(Features::SyncFromYaml).to receive(:declarations).and_return([])
      expect(Navigation::CorePages.visible_to(admin).map(&:key)).not_to include("admin_features")

      allow(Features::SyncFromYaml).to receive(:declarations).and_return([ { slug: "x" } ])
      expect(Navigation::CorePages.visible_to(admin).map(&:key)).to include("admin_features")
    end
  end

  describe "plugin pages" do
    it "adds top-level pages only for review and memories and no plugin-specific records" do
      scope = sign_in_and_scope(member)
      urls = search(scope, "review").pluck("url") + search(scope, "memories").pluck("url")

      expect(urls).to include("/review", "/memories")
      expect(urls.grep(%r{\A/(?:review|calendar|memories)/})).to be_empty
    end

    it "withdraws a plugin's pages when it is disabled and restores them when enabled" do
      scope = sign_in_and_scope(admin)
      review = Navigation::PluginPages.all.find { |page| page.path == "/review" }
      id = Navigation::PluginPages.id(review)
      expect(targets(:resolve, scope, ids: [ id ]).pluck("url")).to eq([ "/review" ])

      plugin = PluginRecord.find_by!(name: "review_workspace")
      plugin.update!(enabled: false)
      get api_v1_app_bootstrap_path
      fresh = response.parsed_body.fetch("go_to").fetch("scope")
      expect(targets(:resolve, fresh, ids: [ id ])).to be_empty
      expect(search(fresh, "review").pluck("url")).not_to include("/review")
    ensure
      plugin&.update!(enabled: true)
    end

    it "does not hard-code any plugin" do
      source = Dir[Rails.root.join("app/services/navigation/{pages,plugin_pages}.rb")].map { |file| File.read(file) }.join
      Syrus::PluginRegistry.all_plugins.map(&:name).each do |name|
        expect(source).not_to match(/["':]#{Regexp.escape(name)}["':\/]/), "#{name} must not be named in the catalog"
      end
    end
  end
end
