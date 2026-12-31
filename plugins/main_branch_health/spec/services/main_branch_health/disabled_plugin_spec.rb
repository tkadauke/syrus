require "rails_helper"

# With the plugin off, Syrus runs without main-branch gating: no work gate, no
# landing pause, no health UI, no workflow kinds, and nothing in core raises.
RSpec.describe "main_branch_health plugin disabled" do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) do
    Factories.repository(user: user).tap do |repo|
      repo.update!(
        risk_profile: "production",
        main_branch_health_enabled: true,
        main_branch_repair_blocks_work: true,
        landing_paused: true,
        ci_health: "broken"
      )
    end
  end
  let_it_be(:job) { Factories.job_record(user: user, repository: repository) }
  let(:workflow) { WorkUnits::Launcher.instantiate(kind: "initial", job: job) }

  def set_plugin_enabled!(enabled)
    PluginRecord.find_or_create_by!(name: "main_branch_health").update!(enabled: enabled)
    Syrus::PluginRegistry.clear_plugin_record_cache!
  end

  it "vetoes workflow starts and landing while enabled" do
    expect(WorkGates.evaluate(workflow: workflow).veto_for(MainBranchHealthProvider::REASON)).to be_present
    expect(StepDispatcher.main_health_blocking?(workflow)).to be(true)
    expect(WorkGates.evaluate(job: job, landing: true).veto_for(MainBranchHealthProvider::REASON)).to be_landing
  end

  it "contributes the dashboard health banner panel with blocked repositories while enabled" do
    repository
    panels = App::UiSlotsPayload.panels_for(slot: "dashboard.banner", context: { user: user }, cacheable: false)

    banner = panels.select { |panel| panel[:component] == "main_branch_health/HealthBanners" }.sole
    expect(banner[:props]["repositories"].map { |repo| repo["id"] }).to eq([ repository.id ])
  end

  context "when disabled" do
    before do
      repository
      set_plugin_enabled!(false)
    end

    after { set_plugin_enabled!(true) }

    it "starts workflows with no gate and does not pause landing" do
      expect(WorkGates.evaluate(workflow: workflow).veto_for(MainBranchHealthProvider::REASON)).to be_nil
      expect(StepDispatcher.main_health_blocking?(workflow)).to be(false)
      expect(WorkGates.evaluate(job: job, landing: true).veto_for(MainBranchHealthProvider::REASON)).to be_nil
      expect(WorkUnits::StartBlock.explain(workflow).fetch(:blocked_reason)).not_to eq("main_branch_health")
    end

    it "contributes no repair classifications, alerts, UI or workflow kinds" do
      expect(Syrus::PluginRegistry.providers_for(:work_gate)).not_to include(MainBranchHealthProvider)
      expect(Syrus::PluginRegistry.providers_for(:repair_classifier)).not_to include(MainBranchHealthProvider)
      expect(Syrus::PluginRegistry.providers_for(:system_alert_provider)).not_to include(MainBranchHealthProvider)
      expect(Workflow::TriggerKind.values).not_to include("main_grader", "main_branch_repair")
      expect(Job::Kind.values).not_to include("main_grader")
      expect(WorkDefinitions.registry.keys).not_to include("main_grader", "main_branch_repair")

      panels = App::UiSlotsPayload.panels_for(slot: "dashboard.banner", context: { user: user }, cacheable: false)
      expect(panels.pluck(:component)).not_to include("main_branch_health/HealthBanners")
      expect(Repositories::PluginRepoTabsPayload.tabs_for(repository: repository, user: user).map { |tab| tab[:id] }).not_to include("health")
      expect(SystemAlerts.outbound_alerts.map(&:id)).not_to include(a_string_matching(/\A(?:stuck|no_progress)_main_branch_repair:/))
    end
  end

  it "is disableable and refuses to disable with a main-branch workflow in flight" do
    manifest = Syrus::PluginRegistry.all_plugins.find { |plugin| plugin.name == "main_branch_health" }
    expect(manifest).to be_disableable
    expect(Admin::PluginDisableGuard.blockers_for(manifest)).to eq([])

    main_job = Factories.job_record(user: user, repository: repository)
    WorkUnits::Launcher.instantiate(kind: "main_grader", job: main_job).update!(state: "running")

    blockers = Admin::PluginDisableGuard.blockers_for(manifest)
    expect(blockers.map(&:kind)).to include("active_workflows")
    expect { Admin::PluginDisableGuard.ensure_disableable!(manifest) }.to raise_error(Admin::PluginDisableGuard::Blocked)
  end
end
