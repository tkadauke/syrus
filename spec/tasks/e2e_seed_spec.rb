require "rails_helper"
require "rake"

RSpec.describe "e2e:seed" do
  before(:all) do
    Rails.application.load_tasks
  end

  before do
    SyrusSearchDatabaseTasks.prepare!
    Rake::Task["e2e:seed"].reenable
    allow(Rails.env).to receive(:development?).and_return(true)
  end

  it "seeds the demo fixtures and marks the demo epic done without raising" do
    expect { Rake::Task["e2e:seed"].invoke }.not_to raise_error

    demo_repo = Repository.find_by!(owner: "demo", name: "syrus-preview")
    demo_user = User.find_by!(email_address: "demo@syrus.local")
    demo_epic = Epic.find_by!(repository: demo_repo, title: "Preview the operator workflow")
    expect(demo_user).to be_chat_available
    expect(demo_user.chat_provider).to eq("codex")
    expect(demo_epic.state).to eq("done")
    expect(demo_epic.done_at).to be_present
    review_fixture = demo_epic.jobs.find_by!(issue_title: "Inspect preview dashboard states").diff_fixture
    expect(review_fixture.fetch("merge_base_sha")).to match(/\A[0-9a-f]{40}\z/)
    expect(review_fixture.fetch("branch_commits").pluck("sha")).to all(match(/\A[0-9a-f]{40}\z/))
    expect(Feature.find_by!(slug: "coding_mode")).to be_enabled
    coding_chat = demo_user.chat_sessions.find_by!(title: "Coding Mode handoff UI")
    expect(coding_chat).to have_attributes(
      mode: "planning",
      repository: demo_repo,
      coding_checkout_branch: "syrus/e2e-coding-mode",
      coding_checkout_uncommitted: true
    )
    expect(coding_chat.pending_actions.pluck(:action)).to contain_exactly("complete_implement_step", "submit_coding_changes")
  end

  # Regression: the Job page stopped rebuilding a cold landing snapshot inline
  # and wakes the landing queue processor instead, which the E2E server never
  # runs. The seeded approved Job then had no landing-queue entry, and the
  # landing-queue spec could not find its "In landing queue" notice.
  it "persists the landing snapshot for the seeded approved and landing Jobs" do
    Rake::Task["e2e:seed"].invoke

    demo_repo = Repository.find_by!(owner: "demo", name: "syrus-preview")
    approved = Job.find_by!(repository: demo_repo, issue_title: "Approve trigger label rollout")
    landing = Job.find_by!(repository: demo_repo, issue_title: "Land approval queue fixture")
    expect(approved.landing_queue_cached_at).to be_present
    expect(landing.landing_queue_cached_at).to be_present
  end

  it "loads browser fixtures from the configured built-in plugin root after seeding users" do
    Dir.mktmpdir do |directory|
      roots = Syrus::PluginRoots.new(application_root: directory, external_path: nil, synced_path: nil)
      allow(Syrus::PluginRoots).to receive(:default).and_return(roots)
      fixture = roots.built_in_root.join("example/e2e/seed.rb")
      fixture.dirname.mkpath
      fixture.write(<<~RUBY)
        File.write(File.join(__dir__, "seeded"), User.find_by!(email_address: "demo@syrus.local").id)
      RUBY

      Rake::Task["e2e:seed"].invoke

      expect(fixture.dirname.join("seeded").read).to eq(User.find_by!(email_address: "demo@syrus.local").id.to_s)
    end
  end

  it "is idempotent: running it twice keeps the original done_at" do
    Rake::Task["e2e:seed"].invoke
    demo_repo = Repository.find_by!(owner: "demo", name: "syrus-preview")
    original_done_at = Epic.find_by!(repository: demo_repo, title: "Preview the operator workflow").done_at

    Rake::Task["e2e:seed"].reenable
    Rake::Task["e2e:seed"].invoke

    demo_epic = Epic.find_by!(repository: demo_repo, title: "Preview the operator workflow")
    expect(demo_epic.done_at).to eq(original_done_at)
  end

  it "enables every plugin required by the e2e suite" do
    required_plugins = %w[
      build_cache
      claude_agent
      codex_agent
      credential_store
      git_history
      k8s_cluster
      mysql_db_browser
      sdlc_pipeline
      spending_insights
      team_directory
      worker_timeline
    ]
    required_plugins.each do |name|
      PluginRecord.find_or_create_by!(name: name).update!(enabled: false, disableable: true)
    end

    expect { Rake::Task["e2e:seed"].invoke }.not_to raise_error

    expect(PluginRecord.where(name: required_plugins).where(enabled: false)).to be_empty
    expect(User.find_by!(email_address: "demo@syrus.local")).to have_attributes(
      agent_provider: "codex",
      chat_provider: "codex"
    )
  end

  # Regression: the seed resets every plugin to its manifest default, and the
  # Design Docs spec opens /design_docs without enabling a default-off plugin
  # first. On CI's fresh database the page was the SPA fallback, and main's e2e
  # check stayed red. A plugin whose e2e spec never enables it has to be
  # enabled by default or by the seed.
  it "leaves no plugin e2e spec relying on an enablement nothing provides" do
    source = Rails.root.join("lib/tasks/e2e.rake").read
    seeded = source[/def enable_e2e_required_plugins!.*?%w\[(.*?)\]/m, 1].to_s.split
    missing = Dir[Rails.root.join("plugins/*/e2e/*.spec.ts")].group_by { |path| path.split("/plugins/").last.split("/").first }.filter_map do |plugin, specs|
      next if specs.any? { |spec| File.read(spec).match?(/enable/i) }

      manifest = Dir[Rails.root.join("plugins", plugin, "lib", "*.rb")].map { |file| File.read(file) }.join("\n")
      next unless manifest.match?(/^\s*default_enabled\s+false\b/)
      next if seeded.include?(plugin)

      plugin
    end

    expect(missing).to eq([])
  end

  # Regression: the Agent Insights fixture needs a plugin-contributed Job kind,
  # and when that kind was not registered the validation error aborted the whole
  # seed. Previews then came up with no data at all, which in turn made every
  # visual review on them report success without reviewing anything. One demo
  # fixture must not be able to take the seed down with it.
  it "skips the Agent Insights fixture instead of aborting when its Job kind is unavailable" do
    allow(Job::Kind).to receive(:values).and_return(Job::Kind.values - [ "agent_insight" ])

    expect { Rake::Task["e2e:seed"].invoke }.not_to raise_error

    expect(Job.where(kind: "agent_insight")).to be_empty
    # The fixtures after the skipped one still landed.
    demo_repo = Repository.find_by!(owner: "demo", name: "syrus-preview")
    expect(Epic.find_by(repository: demo_repo, title: "Preview the operator workflow")).to be_present
  end
end
