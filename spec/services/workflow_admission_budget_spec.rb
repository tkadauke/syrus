require "rails_helper"

RSpec.describe WorkflowAdmissionBudget do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  before { AppSetting.current.update!(workflow_admission_control_enabled: true) }

  def workflow_for(priority: "medium", state: "queued", trigger_kind: "initial", work_unit: true)
    job = Factories.job_record(user: user, repository: repository, priority: priority, state: "queued")
    workflow = Workflows::Initial.instantiate(job: job, agent_provider: "codex")
    workflow.update!(state: state, trigger_kind: trigger_kind)
    attach_work_unit(workflow) if work_unit
    workflow
  end

  def profile(step_kind:, duration: 60, cpu: 5.0, io: 5.0, memory: 20.0, grader_name: "", trigger_kind: "initial", job_kind: "issue", attributed_samples: 0, attributed_duration: nil, attributed_cpu: nil, attributed_io: nil, attributed_memory: nil)
    WorkflowStepResourceProfile.create!(
      repository: repository,
      agent_provider: "codex",
      trigger_kind: trigger_kind,
      step_kind: step_kind,
      grader_name: grader_name,
      job_kind: job_kind,
      sample_count: 40,
      attributed_sample_count: attributed_samples,
      process_attributed_sample_count: attributed_samples,
      host_pressure_sample_count: 40,
      attribution_quality: attributed_samples.positive? ? "mixed" : "host_correlated",
      p90_duration_seconds: duration,
      p90_cpu_pressure: cpu,
      p90_io_pressure: io,
      p90_memory_used_percent: memory,
      p90_process_attributed_duration_seconds: attributed_duration,
      p90_process_attributed_cpu_percent: attributed_cpu,
      p90_process_attributed_io_bytes: attributed_io,
      p90_process_attributed_memory_bytes: attributed_memory,
      p90_attributed_duration_seconds: attributed_duration,
      p90_attributed_cpu_pressure: attributed_cpu,
      p90_attributed_io_pressure: attributed_io,
      p90_attributed_memory_used_percent: attributed_memory,
      timeout_rate: 0.0,
      failure_rate: 0.0,
      last_observed_at: Time.current,
      profile_version: WorkflowStepResourceProfile::PROFILE_VERSION
    )
  end

  # `io_full` is what makes high IO pressure critical rather than merely a
  # warning: `io_pressure_some` alone is one stalled task, which a single large
  # read or write produces on an otherwise idle host.
  def worker_sample(hostname: "worker-1", worker_storage_key: nil, cpu: 5.0, io: 5.0, io_full: nil, memory: 40.0, disk: 25.0)
    WorkerHostHealthSample.create!(
      hostname: hostname,
      role: "worker",
      version: "test",
      observed_at: Time.current,
      worker_storage_key: worker_storage_key,
      cpu_pressure_some: cpu,
      io_pressure_some: io,
      io_pressure_full: io_full,
      memory_used_percent: memory,
      data_root_used_percent: disk,
      raw_metrics: {}
    )
  end

  # A workflow that is merely `state: "running"` contributes no load to a host
  # -- its next Run may well be sitting in the queue this budget just delayed.
  # Only a Run that has actually started is pressure, so a fixture standing in
  # for "active work" has to have one.
  # The floor admits one unit of work per healthy worker before any gate can
  # bite, so a spec that wants to observe a gate has to fill it first.
  def saturate_minimum_progress_floor!
    other = Factories.job_record(user: user, repository: repository, state: "running", priority: "medium", issue_number: 900)
    other_workflow = Workflows::Initial.instantiate(job: other, agent_provider: "codex")
    other_workflow.update!(state: "running")
    attach_work_unit(other_workflow, state: "running")
    step = other_workflow.steps.find_by!(kind: "implement")
    step.update!(state: "running")
    step.runs.create!(
      job: other, trigger_kind: other_workflow.trigger_kind,
      agent_provider: other_workflow.agent_provider, state: "running", started_at: 1.minute.ago
    )
  end

  def executing_workflow_for(**kwargs)
    workflow = workflow_for(state: "running", **kwargs)
    step = workflow.steps.order(:position).first
    step.update!(state: "running")
    step.runs.create!(
      job: workflow.job, trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider, state: "running", started_at: 1.minute.ago
    )
    workflow
  end

  def seed_low_cost_profiles(except: [], attributed: false)
    %w[prepare implement adversarial_review format generate grader_fanout grader_collect dependency_audit summarize test_plan pr_open].each do |step_kind|
      next if except.include?(step_kind)

      if attributed
        profile(
          step_kind: step_kind,
          duration: 10,
          cpu: 1.0,
          io: 1.0,
          memory: 10.0,
          attributed_samples: 30,
          attributed_duration: 10,
          attributed_cpu: 1.0,
          attributed_io: 1.0,
          attributed_memory: 10.0
        )
      else
        profile(step_kind: step_kind, duration: 10, cpu: 1.0, io: 1.0, memory: 10.0)
      end
    end
  end

  def admission_decisions_total(decision)
    Syrus::Metrics.counter(:syrus_admission_decisions_total).samples.to_h
      .sum { |tags, count| tags[:decision] == decision ? count.to_i : 0 }
  end

  before do
    allow(RepoGradeLoopPlan).to receive(:from_syrus_yml).and_return(
      RepoGradeLoopPlan::Result.new(format_configured: true, generate_configured: true, graders_configured: true, source: ".syrus.yml", note: nil)
    )
    seed_low_cost_profiles
  end

  it "admits a workflow when projected pressure is within budget" do
    workflow = workflow_for

    decision = described_class.call(workflow: workflow)

    expect(decision.action).to eq("admit_now")
    expect(decision.reason).to eq("within_budget")
    # The decision is now made by measuring the host, not by predicting what
    # the workflow will cost, so there is no prediction source to report.
    expect(decision.details).to include("decision_basis" => "measured_host_pressure")
  end

  # syrus_admission_decisions_total also lives in the real process registry
  # before its delta is flushed to the cluster total, so this reads
  # the count before/after rather than asserting an absolute value -- other
  # examples in this run may have already incremented the same tag.
  it "increments syrus_admission_decisions_total for the action taken" do
    workflow = workflow_for
    before_count = admission_decisions_total("admit_now")

    described_class.call(workflow: workflow)

    expect(admission_decisions_total("admit_now")).to eq(before_count + 1)
  end

  it "uses an indexable worker role predicate for host telemetry" do
    worker_sample(hostname: "worker-a")
    workflow = workflow_for
    sample_queries = []

    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
      sql = payload[:sql].to_s
      sample_queries << sql if sql.include?("worker_host_health_samples")
    end

    described_class.call(workflow: workflow)

    expect(sample_queries.join("\n")).to include('"worker_host_health_samples"."role" =')
    expect(sample_queries.join("\n")).not_to include("LIKE")
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  it "includes dynamic grader profiles when predicting a grader fanout workflow" do
    profile(step_kind: "grader", grader_name: "production-build-boot", duration: 2_400, cpu: 70.0, io: 40.0, memory: 70.0)
    workflow = workflow_for

    decision = described_class.call(workflow: workflow)

    expect(decision.pressure.dig("candidate", "duration_seconds")).to be >= 2_400
    expect(decision.pressure.dig("candidate", "high_cost")).to be(true)
  end



  it "does not count queued workflows as active predicted pressure" do
    profile(step_kind: "grader", grader_name: "production-build-boot", duration: 2_400, cpu: 20.0, io: 10.0, memory: 40.0)
    queued_peer = workflow_for(state: "queued")
    candidate = workflow_for(state: "queued")

    decision = described_class.call(workflow: candidate)

    expect(queued_peer.reload).to be_queued
    expect(decision.action).to eq("admit_now")
    expect(decision.reason).to eq("within_budget")
    expect(decision.pressure.dig("active", "workflow_count")).to eq(0)
  end

  # Production ran at ~18% agent utilisation with hosts 87% idle because these
  # three accounting errors compounded: per-step pressures summed within a
  # workflow, summed again across workflows, and compared against one host's
  # 100%. `over_budget?` was therefore true whenever anything ran at all, and
  # 88% of admissions only got through on the minimum-progress floor.
  describe "pressure accounting" do
    it "treats a workflow's cost as its peak step, not the sum of every step" do
      WorkflowStepResourceProfile.delete_all
      seed_low_cost_profiles(except: [ "prepare" ])
      profile(step_kind: "prepare", duration: 60, cpu: 30.0, io: 20.0, memory: 30.0)

      decision = described_class.call(workflow: workflow_for)

      # 30.0 (the peak step), not 30.0 plus every other step's contribution.
      expect(decision.pressure.dig("candidate", "cpu_pressure")).to eq(30.0)
    end

    it "measures the budget against the fleet, not a single host" do
      WorkflowStepResourceProfile.delete_all
      seed_low_cost_profiles(except: [ "prepare" ])
      profile(step_kind: "prepare", duration: 2_400, cpu: 70.0, io: 40.0, memory: 40.0)
      3.times { |i| worker_sample(hostname: "worker-#{i}") }
      executing_workflow_for

      decision = described_class.call(workflow: workflow_for)

      # Two workflows at 70 apiece is 140 -- over one host's 100, comfortably
      # inside three healthy workers' 300.
      expect(decision.pressure.dig("projected", "cpu_pressure")).to be > 100.0
      expect(decision.action).to eq("admit_now")
    end

    # The feedback loop: work this budget had just delayed came back as
    # pressure justifying the next delay, so the more it blocked the more it
    # wanted to block.
    it "does not count a workflow whose next Run is only queued as load" do
      WorkflowStepResourceProfile.delete_all
      seed_low_cost_profiles(except: [ "prepare" ])
      profile(step_kind: "prepare", duration: 2_400, cpu: 70.0, io: 40.0, memory: 40.0)
      waiting = workflow_for(state: "running")
      waiting.steps.order(:position).first.runs.create!(
        job: waiting.job, trigger_kind: waiting.trigger_kind,
        agent_provider: waiting.agent_provider, state: "queued"
      )

      decision = described_class.call(workflow: workflow_for)

      expect(decision.pressure.dig("active", "workflow_count")).to eq(0)
      expect(decision.action).to eq("admit_now")
    end
  end


  it "ignores legacy landing workflows in admission pressure" do
    WorkflowStepResourceProfile.delete_all
    seed_low_cost_profiles(except: [ "prepare" ])
    profile(step_kind: "prepare", duration: 2_400, cpu: 70.0, io: 40.0, memory: 70.0)
    legacy = workflow_for(state: "running", trigger_kind: "auto_merge", work_unit: false)
    candidate = workflow_for

    decision = described_class.call(workflow: candidate)

    expect(legacy.reload).to be_running
    expect(decision.action).to eq("admit_now")
    expect(decision.reason).to eq("within_budget")
    expect(decision.pressure.dig("active", "workflow_count")).to eq(0)
    expect(decision.details.fetch("repository_active_workflow_count")).to eq(0)
  end


  it "admits a medium-priority auto-merge below the healthy-worker floor despite conservative default pressure" do
    WorkerHostHealthSample.delete_all
    worker_sample(hostname: "worker-1", cpu: 90.0)
    WorkflowStepResourceProfile.delete_all
    %w[mergeability_preflight grader_fanout grader_collect push auto_merge].each do |step_kind|
      profile(step_kind: step_kind, trigger_kind: "auto_merge", duration: 20, cpu: 2.0, io: 2.0, memory: 20.0)
    end
    landing_job = Factories.job_record(
      user: user,
      repository: repository,
      state: "landing",
      priority: "medium",
      issue_number: 77,
      pr_number: 77,
      branch_name: "syrus/issue-77"
    )
    workflow = Workflows::AutoMerge.instantiate(job: landing_job, agent_provider: "codex")

    decision = described_class.call(workflow: workflow)

    expect(decision.action).to eq("admit_now")
    expect(decision.reason).to eq("minimum_progress_floor")
    expect(decision.override).to be(true)
    expect(decision.details).to include(
      "decision_basis" => "minimum_progress_floor",
      "minimum_progress_floor_used" => true,
      "minimum_progress_floor_reason" => "worker_host_pressure_high",
      "healthy_worker_count" => 1,
      "active_agentic_run_count" => 0,
      "minimum_progress_floor_capacity" => 1
    )
    expect(decision.details.fetch("soft_pressure_gates_present")).to include("worker_host_pressure_high")
  end

  describe "in-flight workflow limit" do
    def running_job_workflow(issue_number:, trigger_kind: "initial")
      job = Factories.job_record(user: user, repository: repository, state: "running", issue_number: issue_number)
      workflow = Workflows::Initial.instantiate(job: job, agent_provider: "codex")
      workflow.update!(state: "running", trigger_kind: trigger_kind)
      workflow
    end

    it "admits freely while the limit is unset" do
      2.times { |i| running_job_workflow(issue_number: 801 + i) }

      decision = described_class.call(workflow: workflow_for)

      expect(decision.action).to eq("admit_now")
    end

    it "delays a new attempt once that many are already under way" do
      AppSetting.current.update!(max_in_flight_workflows: 2)
      2.times { |i| running_job_workflow(issue_number: 811 + i) }

      decision = described_class.call(workflow: workflow_for)

      expect(decision.action).to eq("delay_until")
      expect(decision.reason).to eq("in_flight_workflow_limit")
      expect(decision.details).to include("decision_basis" => "in_flight_workflow_limit")
    end

    it "admits while fewer than the limit are under way" do
      AppSetting.current.update!(max_in_flight_workflows: 3)
      2.times { |i| running_job_workflow(issue_number: 821 + i) }

      expect(described_class.call(workflow: workflow_for).action).to eq("admit_now")
    end

    # The limit paces starts. Once an attempt is admitted, its own later phases
    # must not be held behind it -- that would strand prepared work rather than
    # pace it.
    it "does not hold up a phase boundary of a workflow already in flight" do
      AppSetting.current.update!(max_in_flight_workflows: 1)
      2.times { |i| running_job_workflow(issue_number: 831 + i) }
      workflow = workflow_for(state: "running")

      decision = described_class.call(workflow: workflow, step: workflow.steps.find_by!(kind: "implement"))

      expect(decision.action).to eq("admit_now")
    end

    # A terminal workflow stops counting the moment it finishes, whatever is
    # still on disk behind it: the limit is about work in progress, not about
    # workspaces awaiting cleanup.
    it "stops counting a workflow once it reaches a terminal state" do
      AppSetting.current.update!(max_in_flight_workflows: 2)
      2.times { |i| running_job_workflow(issue_number: 841 + i).update!(state: "failed") }

      expect(described_class.call(workflow: workflow_for).action).to eq("admit_now")
    end

    # Landing drains the queue and main-branch repairs unblock it, so neither
    # is paced by a limit on Job work, and neither consumes it.
    it "neither counts nor paces landing work" do
      AppSetting.current.update!(max_in_flight_workflows: 1)
      landing_job = Factories.job_record(
        user: user,
        repository: repository,
        state: "landing",
        issue_number: 851,
        pr_number: 851,
        branch_name: "syrus/issue-851"
      )
      landing = Workflows::AutoMerge.instantiate(job: landing_job, agent_provider: "codex")
      landing.update!(state: "running")

      expect(described_class.call(workflow: workflow_for).action).to eq("admit_now")

      second_landing_job = Factories.job_record(
        user: user,
        repository: repository,
        state: "landing",
        issue_number: 852,
        pr_number: 852,
        branch_name: "syrus/issue-852"
      )
      second_landing = Workflows::AutoMerge.instantiate(job: second_landing_job, agent_provider: "codex")
      running_job_workflow(issue_number: 853)

      expect(described_class.call(workflow: second_landing).reason).not_to eq("in_flight_workflow_limit")
    end

    it "lets urgent work past the limit" do
      AppSetting.current.update!(max_in_flight_workflows: 1)
      running_job_workflow(issue_number: 861)

      decision = described_class.call(workflow: workflow_for(priority: "urgent"))

      expect(decision.reason).not_to eq("in_flight_workflow_limit")
    end
  end

  it "reserves the next admission slot for blocked landing work before medium initial work" do
    WorkerHostHealthSample.delete_all
    worker_sample(hostname: "worker-1")
    WorkflowStepResourceProfile.delete_all
    %w[prepare implement].each do |step_kind|
      profile(step_kind: step_kind, duration: 20, cpu: 2.0, io: 2.0, memory: 20.0)
    end
    %w[mergeability_preflight grader_fanout grader_collect push auto_merge].each do |step_kind|
      profile(step_kind: step_kind, trigger_kind: "auto_merge", duration: 20, cpu: 2.0, io: 2.0, memory: 20.0)
    end
    landing_job = Factories.job_record(
      user: user,
      repository: repository,
      state: "landing",
      priority: "medium",
      issue_number: 77,
      pr_number: 77,
      branch_name: "syrus/issue-77"
    )
    landing = Workflows::AutoMerge.instantiate(job: landing_job, agent_provider: "codex")
    attach_work_unit(
      landing,
      kind: "auto_merge",
      state: "blocked",
      blocked_reason: "admission_control",
      blocked_until: 1.minute.from_now
    )
    candidate = workflow_for

    decision = described_class.call(workflow: candidate)

    expect(decision.action).to eq("delay_until")
    expect(decision.reason).to eq("landing_queue_capacity_reserved")
    expect(decision.details).to include(
      "decision_basis" => "landing_queue_capacity_reserved",
      "minimum_progress_floor_available" => true
    )
  end

  it "does not reserve landing capacity against another landing candidate" do
    WorkerHostHealthSample.delete_all
    worker_sample(hostname: "worker-1")
    WorkflowStepResourceProfile.delete_all
    %w[mergeability_preflight grader_fanout grader_collect push auto_merge].each do |step_kind|
      profile(step_kind: step_kind, trigger_kind: "auto_merge", duration: 20, cpu: 2.0, io: 2.0, memory: 20.0)
    end
    first_job = Factories.job_record(
      user: user,
      repository: repository,
      state: "landing",
      priority: "medium",
      issue_number: 77,
      pr_number: 77,
      branch_name: "syrus/issue-77"
    )
    first = Workflows::AutoMerge.instantiate(job: first_job, agent_provider: "codex")
    attach_work_unit(first, kind: "auto_merge", state: "blocked", blocked_reason: "admission_control")
    second_job = Factories.job_record(
      user: user,
      repository: repository,
      state: "landing",
      priority: "medium",
      issue_number: 78,
      pr_number: 78,
      branch_name: "syrus/issue-78"
    )
    second = Workflows::AutoMerge.instantiate(job: second_job, agent_provider: "codex")
    attach_work_unit(second, kind: "auto_merge", state: "queued")

    decision = described_class.call(workflow: second)

    # The point of the example is that a landing candidate is not held back by
    # capacity reserved *for* landing. It is now simply admitted, rather than
    # needing the floor to rescue it from a predicted-cost gate.
    expect(decision.action).to eq("admit_now")
    expect(decision.reason).to eq("within_budget")
  end

  # The floor is now a backstop against a *measured* block rather than a
  # predicted one, so the host has to actually be loaded for it to be in play.
  it "resumes delaying once running agentic work reaches the healthy-worker floor" do
    WorkerHostHealthSample.delete_all
    worker_sample(hostname: "worker-1", cpu: 90.0)
    WorkflowStepResourceProfile.delete_all
    profile(step_kind: "prepare", trigger_kind: "retry", duration: 20, cpu: 2.0, io: 2.0, memory: 20.0)
    active = workflow_for(state: "running")
    active_step = active.steps.find_by!(kind: "implement")
    active_step.runs.create!(
      job: active.job,
      user: active.job.user,
      trigger_kind: active.trigger_kind,
      agent_provider: active.agent_provider,
      state: "running",
      started_at: Time.current
    )
    candidate = workflow_for(trigger_kind: "retry")

    decision = described_class.call(workflow: candidate)

    expect(decision.action).to eq("delay_until")
    expect(decision.reason).to eq("worker_host_pressure_high")
    expect(decision.details).to include(
      "healthy_worker_count" => 1,
      "active_agentic_run_count" => 1,
      "minimum_progress_floor_capacity" => 1,
      "minimum_progress_floor_available" => false
    )
  end

  it "admits step-level work when pressure is localized to one storage key with healthy alternatives" do
    WorkerHostHealthSample.delete_all
    worker_sample(hostname: "syrus-worker-compute-bad", worker_storage_key: "storage-critical", io: 90.0, io_full: 85.0)
    worker_sample(hostname: "syrus-worker-home-bad", worker_storage_key: "storage-critical", io: 45.0)
    worker_sample(hostname: "syrus-worker-compute-ok", worker_storage_key: "storage-healthy-a", io: 2.0)
    worker_sample(hostname: "syrus-worker-home-ok", worker_storage_key: "storage-healthy-b", io: 3.0)
    candidate = workflow_for
    step = candidate.first_step

    decision = described_class.call(workflow: candidate, step: step)

    expect(decision.action).to eq("admit_now")
    expect(decision.reason).to eq("within_budget")
    expect(decision.details.fetch("soft_pressure_gates_present")).to eq([ "localized_worker_host_pressure_high" ])
    expect(decision.details).to include(
      "worker_pressure_scope" => "localized",
      "worker_pressure_localized" => true
    )
    expect(decision.details.fetch("pressured_worker_storage_keys")).to contain_exactly(
      include(
        "storage_key" => "storage-critical",
        "hostnames" => contain_exactly("syrus-worker-compute-bad", "syrus-worker-home-bad"),
        "health_level" => "critical"
      )
    )
    expect(decision.details.fetch("healthy_alternative_worker_storage_keys")).to contain_exactly(
      include("storage_key" => "storage-healthy-a", "hostnames" => [ "syrus-worker-compute-ok" ]),
      include("storage_key" => "storage-healthy-b", "hostnames" => [ "syrus-worker-home-ok" ])
    )
    expect(decision.pressure.dig("host", "locality")).to include(
      "scope" => "localized",
      "pressure_localized" => true,
      "pressured_storage_key_count" => 1,
      "healthy_storage_key_count" => 2,
      "healthy_alternatives_present" => true
    )
  end

  it "keeps a minimum-progress floor slot occupied after prepare until the first agentic run exists" do
    WorkerHostHealthSample.delete_all
    worker_sample(hostname: "worker-1", cpu: 90.0)
    WorkflowStepResourceProfile.delete_all
    profile(step_kind: "prepare", trigger_kind: "retry", duration: 20, cpu: 2.0, io: 2.0, memory: 20.0)
    admitted = workflow_for(state: "running")
    admitted.first_step.update_columns(state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago, updated_at: Time.current)
    admitted.update!(
      artifacts: {
        "workflow_admission_override" => {
          "action" => "admit_now",
          "reason" => "minimum_progress_floor",
          "override" => true
        }
      }
    )
    expect(admitted.reload.artifact("workflow_admission_override")).to include("reason" => "minimum_progress_floor")
    candidate = workflow_for(trigger_kind: "retry")

    decision = described_class.new(workflow: candidate).call

    expect(decision.action).to eq("delay_until")
    expect(decision.reason).to eq("worker_host_pressure_high")
    expect(decision.details).to include(
      "active_agentic_run_count" => 0,
      "active_minimum_progress_handoff_count" => 1,
      "minimum_progress_floor_capacity" => 1,
      "minimum_progress_floor_slots_used" => 1,
      "minimum_progress_floor_available" => false
    )
  end

  # Regression: the floor count read each candidate's override artifact on its
  # own. The candidates are every recent active Workflow, so each Workflow
  # start -- and each confirmed chat Job proposal, which starts one -- cost
  # more with every other Workflow already running.
  it "counts minimum-progress handoff slots with one artifact read however many Workflows are active" do
    floor = { "action" => "admit_now", "reason" => "minimum_progress_floor", "override" => true }
    admit = lambda do |override|
      admitted = workflow_for(state: "running")
      admitted.update!(artifacts: { "workflow_admission_override" => override }) if override
    end
    candidate = workflow_for(trigger_kind: "retry")
    handoff_count = lambda do
      reads = []
      counter = lambda do |_name, _started, _finished, _id, payload|
        reads << payload[:sql] if payload[:sql].to_s.match?(/FROM [`"]workflow_artifact_values[`"]/i) && !payload[:cached]
      end
      count = ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        described_class.new(workflow: candidate).send(:active_minimum_progress_handoff_count)
      end
      [ count, reads.size ]
    end

    admit.call(floor)
    one_count, one_reads = handoff_count.call
    admit.call(floor)
    admit.call(floor.merge("reason" => "urgent_priority"))
    admit.call(nil)
    many_count, many_reads = handoff_count.call

    expect([ one_count, many_count ]).to eq([ 1, 2 ])
    expect(many_reads).to eq(one_reads), "read override artifacts #{many_reads} times for 4 active Workflows, #{one_reads} for 1"
  end

  it "releases a minimum-progress handoff slot once the first agentic run has been created" do
    WorkerHostHealthSample.delete_all
    worker_sample(hostname: "worker-1", cpu: 90.0)
    WorkflowStepResourceProfile.delete_all
    %w[prepare implement].each do |step_kind|
      profile(step_kind: step_kind, trigger_kind: "retry", duration: 20, cpu: 2.0, io: 2.0, memory: 20.0)
    end
    admitted = workflow_for(state: "running")
    admitted.first_step.update_columns(state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago, updated_at: Time.current)
    implement_step = admitted.steps.find_by!(kind: "implement")
    implement_step.runs.create!(
      job: admitted.job,
      user: admitted.job.user,
      trigger_kind: admitted.trigger_kind,
      agent_provider: admitted.agent_provider,
      state: "succeeded",
      started_at: 1.minute.ago,
      finished_at: 30.seconds.ago
    )
    admitted.update!(
      artifacts: {
        "workflow_admission_override" => {
          "action" => "admit_now",
          "reason" => "minimum_progress_floor",
          "override" => true
        }
      }
    )
    candidate = workflow_for(trigger_kind: "retry")

    decision = described_class.call(workflow: candidate)

    expect(decision.action).to eq("admit_now")
    expect(decision.reason).to eq("minimum_progress_floor")
    expect(decision.details).to include(
      "active_agentic_run_count" => 0,
      "active_minimum_progress_handoff_count" => 0,
      "minimum_progress_floor_slots_used" => 0
    )
  end

  it "records urgent admission as an override instead of delaying for soft pressure" do
    profile(step_kind: "grader", grader_name: "production-build-boot", duration: 2_400, cpu: 70.0, io: 40.0, memory: 70.0)
    executing_workflow_for
    urgent = workflow_for(priority: "urgent")

    decision = described_class.call(workflow: urgent)

    expect(decision.action).to eq("admit_now")
    expect(decision.override).to be(true)
    expect(decision.reason).to eq("urgent_priority_override")
    expect(decision.details).to include(
      "decision_basis" => "urgent_priority_override",
      "prediction_source" => "host_correlated"
    )
  end

  it "requires an override when current worker health shows hard memory pressure" do
    WorkerHostHealthSample.create!(
      hostname: "worker-1",
      role: "worker",
      version: "test",
      observed_at: Time.current,
      memory_used_percent: 97.0,
      raw_metrics: {}
    )
    workflow = workflow_for

    decision = described_class.call(workflow: workflow)

    expect(decision.action).to eq("requires_override")
    expect(decision.reason).to eq("worker_memory_exhausted")
    expect(decision.details.fetch("decision_basis")).to eq("ambient_pressure")
    expect(decision.pressure.dig("host", "headroom", "memory_used_percent")).to eq(0.0)
  end

  it "admits work when hard pressure is isolated to one worker with a healthy alternative" do
    WorkerHostHealthSample.delete_all
    worker_sample(hostname: "worker-disk-full", worker_storage_key: "storage-full", disk: 97.0)
    worker_sample(hostname: "worker-healthy", worker_storage_key: "storage-healthy", disk: 25.0)
    workflow = workflow_for

    decision = described_class.call(workflow: workflow)

    expect(decision.action).to eq("admit_now")
    expect(decision.reason).to eq("within_budget")
    expect(decision.details.fetch("soft_pressure_gates_present")).to eq([ "localized_worker_host_pressure_high" ])
    expect(decision.pressure.dig("host", "locality")).to include(
      "scope" => "localized",
      "healthy_alternatives_present" => true
    )
  end

  it "keeps the hard block when the only capable worker is under hard pressure" do
    ensure_solid_queue_test_tables!
    WorkerHostHealthSample.delete_all
    worker_sample(hostname: "mac-worker", worker_storage_key: "storage-mac", disk: 97.0)
    worker_sample(hostname: "linux-worker", worker_storage_key: "storage-linux", disk: 25.0)
    SolidQueue::Process.create!(
      hostname: "mac-worker",
      kind: "Worker",
      name: "mac-worker-1",
      pid: 101,
      last_heartbeat_at: Time.current,
      metadata: {
        "hostname" => "mac-worker",
        "worker_storage_key" => "storage-mac",
        "queues" => "runs-macos-arm64",
        "capabilities" => { "os" => [ "macos" ], "arch" => [ "arm64" ] }
      }
    )
    SolidQueue::Process.create!(
      hostname: "linux-worker",
      kind: "Worker",
      name: "linux-worker-1",
      pid: 102,
      last_heartbeat_at: Time.current,
      metadata: {
        "hostname" => "linux-worker",
        "worker_storage_key" => "storage-linux",
        "queues" => "runs",
        "capabilities" => { "os" => [ "linux" ], "arch" => [ "x86_64" ] }
      }
    )
    workflow = workflow_for
    workflow.update!(planned_execution_capabilities: { "os" => [ "macos" ] })

    decision = described_class.call(workflow: workflow)

    expect(decision.action).to eq("requires_override")
    expect(decision.reason).to eq("worker_disk_exhausted")
  end

  it "does not bypass hard worker exhaustion when admission control is disabled" do
    AppSetting.current.update!(workflow_admission_control_enabled: false)
    WorkerHostHealthSample.create!(
      hostname: "worker-1",
      role: "worker",
      version: "test",
      observed_at: Time.current,
      memory_used_percent: 97.0,
      raw_metrics: {}
    )
    workflow = workflow_for

    decision = described_class.call(workflow: workflow)

    expect(decision.action).to eq("requires_override")
    expect(decision.reason).to eq("worker_memory_exhausted")
  end

  it "bypasses soft host pressure when admission control is disabled" do
    actor = Factories.user(email_address: "admin@example.com")
    AppSetting.current.update!(
      workflow_admission_control_enabled: false,
      workflow_admission_control_changed_at: Time.current,
      workflow_admission_control_changed_by_user: actor
    )
    WorkerHostHealthSample.create!(
      hostname: "worker-1",
      role: "worker",
      version: "test",
      observed_at: Time.current,
      cpu_pressure_some: 90.0,
      raw_metrics: {}
    )
    workflow = workflow_for

    decision = described_class.call(workflow: workflow)

    expect(decision.action).to eq("admit_now")
    expect(decision.reason).to eq("admission_control_disabled")
    expect(decision.override).to be(true)
    expect(decision.details).to include(
      "admission_control_disabled" => true,
      "admission_control_disabled_by" => "admin@example.com"
    )
    expect(decision.details.fetch("bypassed_gates")).to include("worker_host_pressure_high")
  end

  it "does not let urgent priority bypass hard worker exhaustion" do
    WorkerHostHealthSample.create!(
      hostname: "worker-1",
      role: "worker",
      version: "test",
      observed_at: Time.current,
      memory_used_percent: 97.0,
      raw_metrics: {}
    )
    workflow = workflow_for(priority: "urgent")

    decision = described_class.call(workflow: workflow)

    expect(decision.action).to eq("requires_override")
    expect(decision.override).to be(false)
  end

  it "uses attributed command profile cost ahead of host-correlated pressure when confident" do
    WorkflowStepResourceProfile.delete_all
    seed_low_cost_profiles(except: [ "prepare" ], attributed: true)
    profile(
      step_kind: "prepare",
      duration: 1_800,
      cpu: 100.0,
      attributed_samples: 30,
      attributed_duration: 60,
      attributed_cpu: 5.0,
      attributed_io: 3.0,
      attributed_memory: 25.0
    )
    workflow = workflow_for
    expected_duration = 60 + ((workflow.steps.count - 1) * 10)

    decision = described_class.call(workflow: workflow)

    expect(decision.action).to eq("admit_now")
    expect(decision.pressure.dig("candidate", "primary_prediction_source")).to eq("command_attributed")
    # Duration still sums across the composed steps -- 60 for prepare plus
    # each low-cost step at 10s -- because that genuinely is how long the
    # workflow will take. Plugin-contributed steps deliberately affect this.
    # Pressure is the peak step, not the sum: the steps run one after another,
    # so 5.0 is the most this workflow contributes at any instant, not 15.0.
    expect(decision.pressure.dig("candidate", "predicted_command_cost")).to include(
      "duration_seconds" => expected_duration,
      "cpu_pressure" => 5.0,
      "io_pressure" => 3.0,
      "memory_used_percent" => 25.0,
      "source" => "command_attributed",
      "confidence" => "process_attributed"
    )
    expect(decision.pressure.dig("candidate", "process_attributed_cost")).to include(
      "duration_seconds" => expected_duration,
      "cpu_percent" => 15.0,
      "memory_bytes" => 25,
      "io_bytes" => 13
    )
    expect(decision.pressure.dig("candidate", "fallback_reasons")).to eq([])
  end



  # The kill switch bypasses the soft gates. Only the measured host gate and
  # the landing reservation remain to bypass -- the predicted-cost throttles
  # and the per-repository cap are gone.
  it "bypasses the soft host-pressure gate when admission control is disabled" do
    AppSetting.current.update!(workflow_admission_control_enabled: false)
    WorkerHostHealthSample.delete_all
    worker_sample(hostname: "worker-1", cpu: 90.0)
    candidate = workflow_for

    decision = described_class.call(workflow: candidate)

    expect(decision.action).to eq("admit_now")
    expect(decision.reason).to eq("admission_control_disabled")
    expect(decision.details.fetch("bypassed_gates")).to include("worker_host_pressure_high")
  end

  it "re-enabling admission restores normal budgeting behavior" do
    AppSetting.current.update!(workflow_admission_control_enabled: true)
    WorkerHostHealthSample.delete_all
    worker_sample(hostname: "worker-1", cpu: 90.0)
    saturate_minimum_progress_floor!
    profile(step_kind: "grader", grader_name: "production-build-boot", duration: 2_400, cpu: 70.0, io: 40.0, memory: 70.0)
    executing_workflow_for
    candidate = workflow_for

    decision = described_class.call(workflow: candidate)

    expect(decision.action).to eq("delay_until")
    expect(decision.reason).to eq("worker_host_pressure_high")
  end


  describe "telemetry_state" do
    it "does not hard-block admission when host telemetry is absent but step profiles are clean" do
      WorkerHostHealthSample.delete_all
      workflow = workflow_for

      decision = described_class.call(workflow: workflow)

      expect(decision.action).to eq("admit_now")
      expect(decision.action).not_to eq("requires_override")
      expect(decision.pressure.dig("host", "telemetry_state")).to eq("absent")
      expect(decision.pressure.dig("host", "sample_count")).to eq(0)
      expect(decision.pressure.dig("host", "max_cpu_pressure")).to eq(0.0)
      expect(decision.pressure.dig("host", "max_memory_used_percent")).to eq(0.0)
      expect(decision.details.fetch("telemetry_state")).to eq("absent")
    end


    it "requires an override from genuinely maxed-out hosts, not merely from missing telemetry" do
      WorkerHostHealthSample.delete_all
      workflow = workflow_for
      expect(described_class.call(workflow: workflow).action).to eq("admit_now")

      WorkerHostHealthSample.create!(
        hostname: "worker-1",
        role: "worker",
        version: "test",
        observed_at: Time.current,
        memory_used_percent: 97.0,
        raw_metrics: {}
      )
      maxed_out = workflow_for

      decision = described_class.call(workflow: maxed_out)

      expect(decision.action).to eq("requires_override")
      expect(decision.reason).to eq("worker_memory_exhausted")
      expect(decision.pressure.dig("host", "telemetry_state")).to eq("present")
    end

    it "labels samples outside the sampling window as stale rather than absent" do
      WorkerHostHealthSample.delete_all
      WorkerHostHealthSample.create!(
        hostname: "worker-1",
        role: "worker",
        version: "test",
        observed_at: 10.minutes.ago,
        cpu_pressure_some: 5.0,
        memory_used_percent: 20.0,
        data_root_used_percent: 20.0,
        raw_metrics: {}
      )
      workflow = workflow_for

      decision = described_class.call(workflow: workflow)

      expect(decision.pressure.dig("host", "telemetry_state")).to eq("stale")
      expect(decision.pressure.dig("host", "sample_count")).to eq(0)
      expect(decision.pressure.dig("host", "max_cpu_pressure")).to eq(0.0)
    end

    it "labels fresh samples within the sampling window as present" do
      WorkerHostHealthSample.delete_all
      worker_sample(hostname: "worker-1")
      workflow = workflow_for

      decision = described_class.call(workflow: workflow)

      expect(decision.pressure.dig("host", "telemetry_state")).to eq("present")
      expect(decision.pressure.dig("host", "sample_count")).to eq(1)
    end
  end
end
