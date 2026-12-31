require "rails_helper"

# The SPA menus are defined in TypeScript. These examples read them as data so
# a destination added to, removed from or renamed in a menu without a matching
# catalog definition fails here instead of silently going missing from Go to.
RSpec.describe Navigation::CorePages do
  def frontend(path) = Rails.root.join("app/frontend", path).read

  let(:definitions) { described_class::DEFINITIONS }
  let(:paths) { definitions.map(&:path) }
  let(:routes) { frontend("routes/App.tsx") }
  let(:admin_nav) { frontend("routes/appChromeV2/adminNav.ts") }
  let(:sidebar_nav) { frontend("routes/appChromeV2/sidebarNav.tsx") }

  # Registered routes that are not destinations: sign-in flows, redirects,
  # actions that create records, OAuth callbacks and aliases of a listed page.
  NOT_DESTINATIONS = %w[
    /session/new /users/new /passwords/new /setup /jobs /jobs/new /epics/new /repositories/new
    /settings /credentials/edit /admin/github_app/confirm /admin/*
  ].freeze

  # The SPA registers this route unconditionally, but the page is the
  # Plugin Runtime plugin's: its admin registration is the only catalog source.
  PLUGIN_OWNED = %w[/admin/plugin_services].freeze

  it "covers every admin menu entry" do
    menu = admin_nav.scan(/\bto: "(\/[^"]*)"/).flatten

    expect(menu).not_to be_empty
    expect(paths).to include(*menu)
  end

  it "covers every settings menu entry" do
    menu = routes.scan(/\bpath: "(\/[^"]*)",\s*active:/).flatten

    expect(menu).to include("/profile", "/settings/agent")
    expect(paths).to include(*menu)
  end

  it "covers every primary sidebar and account menu entry" do
    sidebar = sidebar_nav.scan(/to: \(\) => "(\/[^"]*)"/).flatten
    account = frontend("routes/AppChromeV2.tsx").scan(/to=\{`\$\{prefix\}(\/[a-z_\/]+)`\}/).flatten

    expect(sidebar).to include("/dashboard/jobs", "/repositories")
    expect(account).to include("/profile", "/instance", "/admin")
    # Onboarding is a one-time flow and the admin link is gated separately.
    expect(paths).to include(*(sidebar - %w[/onboarding]), *(account - %w[/admin /onboarding]))
  end

  it "covers every fixed route the SPA registers unless it is a known non-destination" do
    registered = routes.scan(/\bpath: "(\/[^"]*)"/).flatten.uniq.reject { |path| path.match?(%r{[:*]|/plugin/}) }
    expected = registered - NOT_DESTINATIONS - PLUGIN_OWNED

    expect(expected).not_to be_empty
    expect(paths).to include(*expected)
  end

  it "covers every admin queue tab" do
    tabs = frontend("api/adminQueue.ts")[/queueTabs = \[(.*?)\]/m, 1].scan(/"(\w+)"/).flatten

    expect(paths).to include(*tabs.map { |tab| "/admin/queue/#{tab}" })
  end

  it "covers the dashboard sections" do
    sections = frontend("routes/Dashboard.tsx").scan(/path: "(\/dashboard\/\w+)"/).flatten

    expect(sections).not_to be_empty
    expect(paths).to include(*sections)
  end

  it "routes only to paths the SPA can render" do
    registered = routes.scan(/\bpath: "(\/[^"]*)"/).flatten
    queue_tabs = described_class::QUEUE_TABS.map { |tab| "/admin/queue/#{tab}" }

    expect(registered).to include("/admin/queue/:tab")
    expect(paths - registered - queue_tabs).to be_empty
  end

  it "leaves plugin-owned destinations to their registrations" do
    expect(paths).not_to include(*PLUGIN_OWNED)
  end

  it "keeps every parent defined" do
    parents = definitions.filter_map(&:parent)

    expect(parents - definitions.map(&:key)).to be_empty
  end

  it "shows admin destinations only to admins" do
    admin = User.new(global_role: "admin")
    member = User.new(global_role: "user")

    expect(described_class.visible_to(admin).map(&:key)).to include("admin_queue")
    expect(described_class.visible_to(member).select(&:admin?)).to be_empty
    expect(described_class.visible_to(member).map(&:key)).to include("settings_profile", "dashboard")
  end
end
