require "rails_helper"

# Interleaving conformance for ProviderRoutingHolds.lean. The first example
# forces two real HoldAdmission callers through the same pre-lock boundary on
# separate connections. The second forces HoldReevaluator to finish its
# unlocked provider selection while a real HoldRelease races for the Workflow
# lock. Together with the bounded-conflict example, these exercise the Ruby
# transitions represented by the model rather than a duplicate test policy.
RSpec.describe "Provider-routing holds model conformance", :ci_only do
  self.use_transactional_tests = false

  before do
    allow(RepoGradeLoopPlan).to receive(:for_job).and_return(
      RepoGradeLoopPlan::Result.new(
        format_configured: false, generate_configured: false,
        graders_configured: false, source: nil, note: nil
      )
    )
    stub_no_workflow_judges
    allow(App::ProviderAvailability).to receive(:for_user).and_return(nil)
    allow(AgentProviders.for("claude")).to receive(:available_models).and_return([])
  end

  it "admits at most one active hold under concurrent writers" do
    job, workflow, decision = held_workflow
    original = workflow.provider_routing_holds.active.sole
    ProviderRouting::HoldRelease.call(hold: original, user: job.user, reason: "Retry admission")
    barrier = nil

    allow_any_instance_of(Workflow).to receive(:lock!).and_wrap_original do |method, *args|
      barrier&.wait(:before_workflow_lock)
      method.call(*args)
    end

    writers = 2.times.map do
      lambda do |writer_barrier|
        barrier = writer_barrier
        ProviderRouting::HoldAdmission.apply!(
          workflow: Workflow.find(workflow.id), decision: decision
        )
      end
    end

    run_concurrent_writers(writers, cleanup: cleanup_for(job)) do
      holds = ProviderRoutingHold.where(workflow_id: workflow.id)
      expect(holds.active.count).to eq(1)
      expect(holds.active.sole.active_workflow_id).to eq(workflow.id)
      expect(original.reload).to have_attributes(status: "released", active_workflow_id: nil)
    end
  end

  it "never writes a concurrently released hold back as active" do
    availability = { usage: { remaining_percent: 5.0, observed_at: Time.current.iso8601 } }
    allow(App::ProviderAvailability).to receive(:for_user).and_return(availability)
    job, workflow, = held_workflow(
      conditions: { usage: { provider: "claude", remaining_percent_less_than: 10 } },
      resumption: { mode: "when_conditions_clear" }
    )
    hold = workflow.provider_routing_holds.active.sole
    barrier = nil
    release_finished = Queue.new

    allow(ProviderRouting::AvailabilitySelector).to receive(:call).and_wrap_original do |method, **args|
      result = method.call(**args)
      barrier&.wait(:selection_finished)
      release_finished.pop
      result
    end

    writers = [
      lambda do |writer_barrier|
        barrier = writer_barrier
        ProviderRouting::HoldReevaluator.call(workflow: Workflow.find(workflow.id))
      end,
      lambda do |writer_barrier|
        barrier = writer_barrier
        writer_barrier.wait(:selection_finished)
        ProviderRouting::HoldRelease.call(
          hold: ProviderRoutingHold.find(hold.id), user: job.user, reason: "Continue"
        )
        release_finished << true
      end
    ]

    run_concurrent_writers(writers, cleanup: cleanup_for(job)) do
      expect(hold.reload).to have_attributes(status: "released", active_workflow_id: nil)
      expect(ProviderRoutingHold.where(workflow_id: workflow.id).active).to be_empty
    end
  end

  it "terminates admission after the second uniqueness conflict" do
    job, workflow, decision = held_workflow
    calls = 0
    allow_any_instance_of(ProviderRoutingHold).to receive(:save!) do
      calls += 1
      raise ActiveRecord::RecordNotUnique
    end

    expect {
      ProviderRouting::HoldAdmission.apply!(workflow: workflow, decision: decision)
    }.to raise_error(ActiveRecord::RecordNotUnique)
    expect(calls).to eq(2)
  ensure
    cleanup_for(job).call if job
  end

  def held_workflow(conditions: {}, resumption: { mode: "manual" })
    job = Factories.job(job_provider_setting: "default")
    ProviderRoutingRule.create!(
      scope_type: "repository", scope_id: job.repository_id, task_key: "initial",
      candidates: [], conditions: conditions,
      action: { type: "hold", reason: "Conformance hold", resumption: resumption }
    )
    decision = nil
    allow(ProviderRouting::HoldAdmission).to receive(:apply!).and_wrap_original do |method, **args|
      decision ||= args.fetch(:decision)
      method.call(**args)
    end
    workflow = Workflows::Initial.instantiate(job: job)
    [ job, workflow, decision ]
  end

  def cleanup_for(job)
    lambda do
      user = job.user
      intents = WorkIntent.where(scope_type: "job", scope_id: job.id)
      units = WorkUnit.where(work_intent_id: intents.select(:id))
      WorkUnitLock.where(work_unit_id: units.select(:id)).delete_all
      WorkUnitMember.where(work_unit_id: units.select(:id)).delete_all
      units.delete_all
      intents.delete_all
      job.repository.destroy!
      complete_memory_offboarding!(user)
    end
  end
end
