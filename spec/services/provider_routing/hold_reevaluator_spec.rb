require "rails_helper"

RSpec.describe ProviderRouting::HoldReevaluator do
  let(:job) { Factories.job_with_run(job_provider_setting: "default") }

  before do
    allow(RepoGradeLoopPlan).to receive(:for_job).and_return(
      RepoGradeLoopPlan::Result.new(format_configured: false, generate_configured: false, graders_configured: false, source: nil, note: nil)
    )
    stub_no_workflow_judges
    allow(App::ProviderAvailability).to receive(:for_user).and_return(nil)
    allow(AgentProviders.for("claude")).to receive(:available_models).and_return([])
  end

  it "persists evidence and schedules timed holds without creating a Run" do
    wake_at = 1.hour.from_now.change(usec: 0)
    rule = ProviderRoutingRule.create!(
      scope_type: "repository", scope_id: job.repository_id, task_key: "initial", candidates: [],
      action: { type: "hold", reason: "Maintenance", resumption: { mode: "until_time", at: wake_at.iso8601 } }
    )

    expect {
      @workflow = Workflows::Initial.instantiate(job: job)
    }.to have_enqueued_job(WorkflowPhaseAdmissionJob).at(wake_at)

    hold = @workflow.provider_routing_holds.active.sole
    expect(hold).to have_attributes(provider_routing_rule: rule, resumption_mode: "until_time", next_reevaluation_at: wake_at)
    expect(hold.condition_evidence).to include("matched" => true)
    expect(hold.matched_scope).to include("source_scope" => "repository")
    expect(@workflow.runs).to be_empty
  end

  it "restarts ordered resolution after a timed hold wakes and selects the next rule" do
    first = ProviderRoutingRule.create!(
      scope_type: "repository", scope_id: job.repository_id, position: 1, task_key: "initial", candidates: [],
      action: { type: "hold", resumption: { mode: "until_time", at: 1.minute.ago.iso8601 } }
    )
    second = ProviderRoutingRule.create!(
      scope_type: "repository", scope_id: job.repository_id, position: 2, task_key: "initial",
      candidates: [ { provider: "claude" } ]
    )
    workflow = Workflows::Initial.instantiate(job: job)

    expect(described_class.call(workflow: workflow, step: workflow.first_step)).to be(true)
    expect(workflow.provider_routing_holds.active).to be_empty
    expect(workflow.provider_routing_holds.sole).to have_attributes(status: "cleared", release_kind: "time_elapsed", provider_routing_rule: first)
    expect(workflow.reload.artifact("agent_provider_routing_decision").dig("routing_resolution", "matched_rule", "id")).to eq(second.id)
  end

  it "clears a conditions hold after provider usage recovers" do
    availability = { usage: { remaining_percent: 5.0, observed_at: Time.current.iso8601 } }
    allow(App::ProviderAvailability).to receive(:for_user) { availability }
    ProviderRoutingRule.create!(
      scope_type: "repository", scope_id: job.repository_id, position: 1, task_key: "initial", candidates: [],
      conditions: { usage: { provider: "claude", remaining_percent_less_than: 10 } },
      action: { type: "hold", resumption: { mode: "when_conditions_clear" } }
    )
    ProviderRoutingRule.create!(
      scope_type: "repository", scope_id: job.repository_id, position: 2, task_key: "initial",
      candidates: [ { provider: "claude" } ]
    )
    workflow = Workflows::Initial.instantiate(job: job)
    expect(workflow.provider_routing_holds.active.sole.condition_evidence.dig("conditions", "usage", "actual", "remaining_percent")).to eq(5.0)

    availability = { usage: { remaining_percent: 50.0, observed_at: Time.current.iso8601 } }

    expect(described_class.call(workflow: workflow, step: workflow.first_step)).to be(true)
    expect(workflow.provider_routing_holds.active).to be_empty
    expect(workflow.reload.artifact("agent_provider_routing_decision").dig("routing_resolution", "matched_rule", "position")).to eq(2)
  end

  it "releases once under concurrent operator requests and records the actor and reason" do
    rule = ProviderRoutingRule.create!(
      scope_type: "repository", scope_id: job.repository_id, task_key: "initial", candidates: [],
      action: { type: "hold", reason: "Approval required", resumption: { mode: "manual" } }
    )
    workflow = Workflows::Initial.instantiate(job: job)
    hold = workflow.provider_routing_holds.active.sole

    expect {
      ProviderRouting::HoldRelease.call(hold: hold, user: job.user, reason: "Approved")
    }.to have_enqueued_job(WorkflowPhaseAdmissionJob).once

    expect(hold.reload).to have_attributes(status: "released", released_by_user: job.user, release_reason: "Approved", release_kind: "manual")
    expect(workflow.reload.artifact("released_provider_routing_hold_rule_ids")).to include(rule.id)
  end

  it "finishes the wake when release is retried after enqueue failure" do
    rule = ProviderRoutingRule.create!(
      scope_type: "repository", scope_id: job.repository_id, task_key: "initial", candidates: [],
      action: { type: "hold", resumption: { mode: "manual" } }
    )
    workflow = Workflows::Initial.instantiate(job: job)
    hold = workflow.provider_routing_holds.active.sole
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    WorkflowPhaseAdmissionJob.enqueue_once(workflow.id)
    allow(WorkflowPhaseAdmissionJob).to receive(:perform_later).and_raise(ActiveJob::EnqueueError)

    expect {
      ProviderRouting::HoldRelease.call(hold: hold, user: job.user, reason: "Approved")
    }.to raise_error(ActiveJob::EnqueueError)
    expect(hold.reload).to have_attributes(status: "released", release_reason: "Approved")
    expect(workflow.reload.artifact("released_provider_routing_hold_rule_ids")).to include(rule.id)

    allow(WorkflowPhaseAdmissionJob).to receive(:perform_later).and_call_original
    expect {
      ProviderRouting::HoldRelease.call(hold: hold, user: job.user, reason: "Approved")
    }.to have_enqueued_job(WorkflowPhaseAdmissionJob).with(workflow.id)
  end

  it "allows a workflow to be held again after its previous hold was released" do
    rule = ProviderRoutingRule.create!(
      scope_type: "repository", scope_id: job.repository_id, task_key: "initial", candidates: [],
      action: { type: "hold", resumption: { mode: "manual" } }
    )
    admitted_decision = nil
    allow(ProviderRouting::HoldAdmission).to receive(:apply!).and_wrap_original do |method, **arguments|
      admitted_decision ||= arguments.fetch(:decision)
      method.call(**arguments)
    end
    workflow = Workflows::Initial.instantiate(job: job)
    original_hold = workflow.provider_routing_holds.active.sole
    ProviderRouting::HoldRelease.call(hold: original_hold, user: job.user, reason: "Try another provider")

    ProviderRouting::HoldAdmission.apply!(workflow: workflow, decision: admitted_decision)

    expect(original_hold.reload).to have_attributes(status: "released", active_workflow_id: nil)
    expect(workflow.provider_routing_holds.active.sole).to have_attributes(
      provider_routing_rule: rule,
      active_workflow_id: workflow.id
    )
    expect(workflow.provider_routing_holds.count).to eq(2)
  end

  it "raises after retrying an admission conflict once" do
    rule = ProviderRoutingRule.create!(
      scope_type: "repository", scope_id: job.repository_id, task_key: "initial", candidates: [],
      action: { type: "hold", resumption: { mode: "manual" } }
    )
    admitted_decision = nil
    allow(ProviderRouting::HoldAdmission).to receive(:apply!).and_wrap_original do |method, **arguments|
      admitted_decision ||= arguments.fetch(:decision)
      method.call(**arguments)
    end
    workflow = Workflows::Initial.instantiate(job: job)
    allow_any_instance_of(ProviderRoutingHold).to receive(:save!).and_raise(ActiveRecord::RecordNotUnique)

    expect {
      ProviderRouting::HoldAdmission.apply!(workflow: workflow, decision: admitted_decision)
    }.to raise_error(ActiveRecord::RecordNotUnique)
  end

  it "does not reactivate a hold released while its reevaluation is selecting a provider" do
    availability = { usage: { remaining_percent: 5.0, observed_at: Time.current.iso8601 } }
    allow(App::ProviderAvailability).to receive(:for_user).and_return(availability)
    rule = ProviderRoutingRule.create!(
      scope_type: "repository", scope_id: job.repository_id, task_key: "initial", candidates: [],
      conditions: { usage: { provider: "claude", remaining_percent_less_than: 10 } },
      action: { type: "hold", resumption: { mode: "when_conditions_clear" } }
    )
    workflow = Workflows::Initial.instantiate(job: job)
    hold = workflow.provider_routing_holds.active.sole
    allow(ProviderRouting::AvailabilitySelector).to receive(:call).and_wrap_original do |method, **arguments|
      ProviderRouting::HoldRelease.call(hold: hold, user: job.user, reason: "Continue now")
      method.call(**arguments)
    end

    expect(described_class.call(workflow: workflow, step: workflow.first_step)).to be(true)

    expect(hold.reload).to have_attributes(status: "released", release_reason: "Continue now")
    expect(workflow.provider_routing_holds.active).to be_empty
    expect(workflow.reload.artifact("released_provider_routing_hold_rule_ids")).to include(rule.id)
  end
end
