require "rails_helper"

RSpec.describe PlannedExecutionOverrides::Operation do
  let(:user) { Factories.user(admin: true) }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job_record(user: user, repository: repository, state: "queued") }
  let(:workflow) { Workflow.create!(job: job, user: user, trigger_kind: "initial", state: "queued") }
  let(:step) { workflow.steps.create!(kind: "prepare", position: 1, state: "queued") }
  let(:run) { step.runs.create!(job: job, user: user, trigger_kind: "initial", state: "queued") }

  before do
    missing_workspace = Pathname.new(Dir.tmpdir).join("planned-execution-override-spec-#{SecureRandom.hex}")
    allow(WorkflowWorkspace).to receive(:path_for).and_return(missing_workspace)
  end

  def operation(profile: "linux", reason: "Correct classifier placement", expected_revision: nil)
    described_class.new(job: job, profile: profile, actor: user, reason: reason, provenance: "spec", expected_revision: expected_revision)
  end

  it "updates a queued zero-start Run Job and Workflow, audits it, and re-resolves the queued Run" do
    run
    allow(SolidQueue::Job.connection).to receive(:table_exists?).and_call_original
    allow(SolidQueue::Job.connection).to receive(:table_exists?).with(:solid_queue_jobs).and_return(false)
    job.update!(planned_execution_capabilities: ExecutionPlacementProfile.fetch("ios_xcode").capabilities, planned_execution_source: "classifier")
    workflow.update!(planned_execution_capabilities: ExecutionPlacementProfile.fetch("ios_xcode").capabilities, planned_execution_source: "classifier")
    result = nil
    expect { result = operation.apply! }.to have_enqueued_job(RunJob).with(run.id)

    expect(result.as_json).to include(eligible: true, profile: "linux")
    expect(job.reload.planned_execution_capabilities).to eq("os" => [ "linux" ])
    expect(workflow.reload.planned_execution_capabilities).to eq("os" => [ "linux" ])
    expect(job.planned_execution_overrides.sole).to have_attributes(user: user, profile: "linux", provenance: "spec", reason: "Correct classifier placement")
  end

  it "updates backlog placement before an initial Workflow exists" do
    job.workflows.destroy_all
    job.update!(state: "backlog")

    expect(operation(profile: "macos_desktop").apply!.workflow).to be_nil
    expect(job.reload.planned_execution_capabilities).to eq(ExecutionPlacementProfile.fetch("macos_desktop").capabilities)
  end

  it "updates a pristine blocked-by-Epic Job atomically without releasing its dependency block" do
    job.workflows.destroy_all
    job.update!(state: "blocked_by_epic")

    result = operation(profile: "macos_desktop").apply!

    expect(result.eligible).to be(true)
    expect(job.reload).to have_attributes(state: "blocked_by_epic", planned_execution_capabilities: { "os" => [ "macos" ] })
    expect(job.planned_execution_overrides.sole).to be_present
  end

  it "refuses a blocked-by-Epic Job with Workflow or Run history" do
    run
    job.update!(state: "blocked_by_epic")

    expect(operation.inspect.reason).to include("already has Workflow or Run history")
    expect { operation.apply! }.to raise_error(described_class::Unsafe)
  end

  it "refuses a blocked-by-Epic Job with a mutable workspace using an actionable error" do
    workflow
    job.update!(state: "blocked_by_epic")
    Dir.mktmpdir do |dir|
      allow(WorkflowWorkspace).to receive(:path_for).with(workflow).and_return(Pathname.new(dir))

      expect(operation.inspect).to have_attributes(eligible: false, reason: include("mutable workspace or worker assignment"))
      expect { operation.apply! }.to raise_error(described_class::Unsafe)
    end
  end

  it "refuses a blocked-by-Epic Job with WorkUnit execution history" do
    job.workflows.destroy_all
    job.update!(state: "blocked_by_epic")
    intent = WorkIntent.create!(kind: "initial", state: "requested", repository: repository, scope_type: "job", scope_id: job.id)
    unit = WorkUnit.create!(work_intent: intent, kind: "initial", state: "queued", repository: repository, scope_type: "job", scope_id: job.id)
    unit.work_unit_members.create!(job: job, role: "primary")

    expect(operation.inspect.reason).to include("WorkUnit execution history")
    expect { operation.apply! }.to raise_error(described_class::Unsafe)
  end

  it "starts a queued initial Workflow with no Run after changing its lane" do
    job.update!(planned_execution_capabilities: ExecutionPlacementProfile.fetch("macos_desktop").capabilities)
    empty_workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)

    operation(profile: "linux").apply!

    expect(empty_workflow.reload.planned_execution_capabilities).to eq(ExecutionPlacementProfile.fetch("linux").capabilities)
    expect(empty_workflow.runs).to include(have_attributes(state: "queued"))
  end

  it "refuses running work and a Run that has started" do
    job.update!(state: "running")
    expect(operation.inspect.reason).to include("once #{job.slug} is running")

    job.update!(state: "queued")
    run.update_columns(started_at: Time.current)
    expect(operation.inspect.reason).to include("has already started")
  end

  describe "#inspect(lightweight: true)" do
    it "reports the same refusal for a running Job without reading its Workflow or Run history" do
      job.update!(state: "running")
      run
      full = operation.inspect

      queries = []
      callback = lambda do |_name, _started, _finished, _id, payload|
        queries << payload[:sql] unless payload[:name] == "SCHEMA" || payload[:cached]
      end
      light = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { operation.inspect(lightweight: true) }

      expect(light).to have_attributes(eligible: false, reason: full.reason, runs: [], worker_available: nil)
      expect(queries.grep(/FROM ["`]?(runs|workflows)["`]?/i)).to be_empty
    end

    it "reads only history columns, leaves the loaded Job's associations alone, and keeps a queued Job eligible" do
      run
      job.dependencies.load
      queries = []
      callback = lambda do |_name, _started, _finished, _id, payload|
        queries << payload[:sql] unless payload[:name] == "SCHEMA" || payload[:cached]
      end

      result = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { operation.inspect(lightweight: true) }

      expect(result.eligible).to be(true)
      expect(result.runs.map(&:id)).to eq([ run.id ])
      expect(job.association(:dependencies)).to be_loaded
      expect(queries.grep(/SELECT ["`]?(runs|workflows)["`]?\.\*/i)).to be_empty
    end
  end

  it "refuses a queued Job when another Workflow or Run exists outside the initial attempt" do
    run
    retry_workflow = Workflow.create!(job: job, user: user, trigger_kind: "retry", state: "failed")
    retry_step = retry_workflow.steps.create!(kind: "implement", position: 1, state: "failed")
    retry_step.runs.create!(job: job, user: user, trigger_kind: "retry", state: "failed", started_at: 1.minute.ago)

    inspection = operation.inspect

    expect(inspection.eligible).to be(false)
    expect(inspection.reason).to include("without exactly one initial Workflow")
    expect { operation.apply! }.to raise_error(described_class::Unsafe)
    expect(job.reload.planned_execution_overrides).to be_empty
  end

  it "refuses backlog placement when any execution history already exists" do
    run
    job.update!(state: "backlog")

    expect(operation.inspect.reason).to include("already has Workflow or Run history")
  end

  it "commits placement and requests durable reconciliation when replacement enqueue fails" do
    run
    allow(SolidQueue::Job.connection).to receive(:table_exists?).and_call_original
    allow(SolidQueue::Job.connection).to receive(:table_exists?).with(:solid_queue_jobs).and_return(false)
    allow_any_instance_of(Run).to receive(:reenqueue!).and_raise(ActiveJob::EnqueueError, "queue unavailable")
    result = nil
    expect { result = operation(profile: "macos_desktop").apply! }
      .to have_enqueued_job(WorkEngine::ReconcileJob).with(hash_including(source: described_class.name, job_id: job.id))

    expect(result.dispatch_status).to eq("reconciliation_requested")
    expect(result.dispatch_error).to include("queue unavailable")
    expect(job.reload.planned_execution_capabilities).to eq(ExecutionPlacementProfile.fetch("macos_desktop").capabilities)
    expect(workflow.reload.planned_execution_capabilities).to eq(ExecutionPlacementProfile.fetch("macos_desktop").capabilities)
    expect(run.reload).to be_queued
    expect(job.planned_execution_overrides.sole).to be_present
  end

  it "leaves durable queued work for the recurring reconciler when the immediate recovery enqueue also fails" do
    run
    allow_any_instance_of(Run).to receive(:reenqueue!).and_raise(ActiveJob::EnqueueError, "runs queue unavailable")
    allow(WorkEngine::ReconcileJob).to receive(:perform_later).and_raise(ActiveJob::EnqueueError, "control queue unavailable")

    result = operation(profile: "linux").apply!

    expect(result.dispatch_status).to eq("reconciliation_requested")
    expect(run.reload).to be_queued
    expect(workflow.reload).to be_queued
    expect(job.planned_execution_overrides.sole).to be_present
  end

  it "refuses a stale confirmed repair without partial updates" do
    before = job.planned_execution_json
    stale_revision = job.entity_revision
    job.update!(priority: "high")

    expect { operation(profile: "macos_desktop", expected_revision: stale_revision).apply! }
      .to raise_error(described_class::Unsafe)
    expect(job.reload.planned_execution_json).to eq(before)
    expect(job.planned_execution_overrides).to be_empty
  end

  it "keeps every named profile OS-only and rejects unknown profiles" do
    desktop = operation(profile: "macos_desktop").inspect.after.fetch("capabilities")
    ios = operation(profile: "ios_xcode").inspect.after.fetch("capabilities")

    expect(desktop).to eq("os" => [ "macos" ])
    expect(ios).to eq("os" => [ "macos" ])
    expect(ExecutionPlacementProfile::PROFILES.values).to all(satisfy { |definition| definition.fetch("capabilities").keys == [ "os" ] })
    expect { operation(profile: "windows") }.to raise_error(ArgumentError)
  end
end
