require "rails_helper"

RSpec.describe "Navigation pages catalog", type: :request do
  # The first account becomes the admin, so create it before the member.
  let!(:admin) { Factories.user(global_role: "admin") }
  let(:member) { Factories.user(global_role: "user") }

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
      urls = search(scope, "re").pluck("url") + search(scope, "memories").pluck("url")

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
