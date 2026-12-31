require "rails_helper"
require "tmpdir"
require "fileutils"

RSpec.describe App::JobDetailPayload, :ci_only do
  include HeavySortStatements

  let(:user) { Factories.user }
  let(:repo) { Factories.repository(user: user) }

  def payload_for(job)
    described_class.build(job: job, user: user)
  end

  def workflows_payload_for(job, params: {})
    described_class.workflows(job: job, user: user, params: params)
  end

  def capture_sql
    queries = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      next if payload[:cached] || payload[:name] == "SCHEMA"

      queries << payload[:sql]
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    queries
  end

  describe ".workflows" do
    it "includes the owning job id so clients can reject stale route payloads" do
      job = Factories.job_record(user: user, repository: repo)

      expect(workflows_payload_for(job).fetch(:job_id)).to eq(job.id)
    end

    it "keeps the workflows ETag stable while a Run remains queued" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(workflow: workflow, kind: "implement", position: 0, state: "running")
      Run.create!(job: job, step: step, trigger_kind: "initial", state: "queued")

      first = described_class.workflows_etag(job: job, user: user)
      travel 1.second

      expect(described_class.workflows_etag(job: job, user: user)).to eq(first)
    end
  end

  # Only this historical duplicate predates active_dedup_key uniqueness.
  def legacy_duplicate_unit(original, workflow)
    unit = original.dup
    unit.workflow = workflow
    unit.active_dedup_key = nil
    unit.save!(validate: false)
    unit.work_unit_members.create!(job: workflow.job, role: "primary")
  end

  describe "#workflows_json" do
    before do
      AppSetting.current.update!(show_work_unit_debug: true)
    end

    it "presents consumed failures as failed, overridden without rewriting workflow state" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(workflow:, kind: "grader", position: 0, state: "failed")
      override = WorkflowOutcomeOverride.record!(
        gate_failure: { outcome: "failed", technically_overridable: true, structural: false,
                        gate_identity: "rspec", evidence_digest: "d" * 64 },
        job:, workflow:, step:, actor: user, gate_kind: "implementation_grader",
        gate_identity: "rspec", candidate_head_sha: "a" * 40, plan_version: "plan-v1",
        evidence_digest: "d" * 64, channel: "ui", reason: "Confirmed false positive",
        permission_decision: { "policy" => "allow" }
      )
      allow(WorkflowOutcomeOverrides::Telemetry).to receive(:record_consumed)
      override.consume!(override.fingerprint)

      serialized = workflows_payload_for(job).fetch(:workflows).find { |item| item[:id] == workflow.id }

      expect(serialized[:state]).to eq("running")
      expect(serialized.fetch(:outcome_overrides).sole).to include(
        effective_state: "failed, overridden", gate_kind: "implementation_grader",
        gate_identity: "rspec", reason: "Confirmed false positive"
      )
    end

    it "labels review panel member steps with their providers" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      coordinator = Step.create!(
        workflow: workflow,
        kind: "adversarial_review",
        position: 0,
        iteration: 1,
        loop_id: "adversarial-review",
        details: { "panel_fanout" => true, "panel_id" => "panel-1" }
      )
      codex = Step.create!(
        workflow: workflow,
        kind: "adversarial_review",
        position: 1,
        iteration: 1,
        loop_id: "adversarial-review",
        details: { "panel_member" => true, "panel_id" => "panel-1", "provider" => "codex" }
      )
      claude = Step.create!(
        workflow: workflow,
        kind: "adversarial_review",
        position: 2,
        iteration: 1,
        loop_id: "adversarial-review",
        details: { "panel_member" => true, "panel_id" => "panel-1", "provider" => "claude" }
      )
      aggregate = Step.create!(
        workflow: workflow,
        kind: "review_panel_collect",
        position: 3,
        iteration: 1,
        loop_id: "adversarial-review",
        details: { "panel_review_kind" => "adversarial_review", "panel_id" => "panel-1" }
      )

      steps = workflows_payload_for(job).dig(:workflows, 0, :steps).index_by { |step| step[:id] }

      expect(steps.values_at(coordinator.id, codex.id, claude.id, aggregate.id).map { |step| step[:display_name] }).to eq(
        [ "Adversarial review", "Codex", "Claude", "Aggregate review panel" ]
      )
    end

    it "preloads external artifact values for the paginated workflow list" do
      job = Factories.job_record(user: user, repository: repo)
      3.times do |index|
        Workflow.create!(
          job: job,
          trigger_kind: "retry",
          artifacts: { "iterations" => [ [ { "output" => "round #{index}" } ] ] }
        )
      end

      queries = capture_sql do
        expect(workflows_payload_for(job).fetch(:workflows).pluck(:id)).to match_array(job.workflows.ids)
      end
      expect(queries.grep(/FROM [`"]?workflow_artifact_values[`"]?/i).size).to be <= 1
    end

    it "includes queue_wait only for queued runs" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(workflow: workflow, kind: "implement", position: 0, state: "running")
      queued = Run.create!(job: job, step: step, trigger_kind: "initial", state: "queued")
      running = Run.create!(job: job, step: step, trigger_kind: "initial", state: "running", started_at: Time.current)
      # Solid Queue tables are absent from the single-database test environment.
      allow(RunQueueDiagnosis).to receive(:call).and_call_original
      allow(RunQueueDiagnosis).to receive(:call).with(queued).and_return(kind: "no_run_job", details: {})

      runs = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs).index_by { |item| item[:id] }

      expect(runs.fetch(queued.id)[:queue_wait]).to eq(kind: "no_run_job", details: {})
      expect(runs.fetch(running.id)[:queue_wait]).to be_nil
      expect(RunQueueDiagnosis).not_to have_received(:call).with(running)
    end

    it "does not cache queue_wait while Solid Queue state can change independently" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(workflow: workflow, kind: "implement", position: 0, state: "running")
      queued = Run.create!(job: job, step: step, trigger_kind: "initial", state: "queued")
      allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
      # Queue state changes independently of the cached workflow tree.
      diagnosis = { kind: "no_run_job", details: {} }
      allow(RunQueueDiagnosis).to receive(:call).and_call_original
      allow(RunQueueDiagnosis).to receive(:call).with(queued) { diagnosis }

      first = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0, :queue_wait)
      diagnosis = { kind: "no_live_workers", details: { queue_name: "runs" } }
      hits = []
      capture = lambda do |*, event|
        hits << event[:key] if event[:hit] && event[:key].to_s.start_with?(App::JobWorkflowsSnapshotCache::CACHE_NAMESPACE)
      end
      second = ActiveSupport::Notifications.subscribed(capture, "cache_read.active_support") do
        workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0, :queue_wait)
      end

      expect(first[:kind]).to eq("no_run_job")
      expect(second[:kind]).to eq("no_live_workers")
      expect(hits).not_to be_empty
      cached_workflows = Rails.cache.read(hits.first)
      expect(cached_workflows.dig(0, :steps, 0, :runs, 0, :queue_wait)).to be_nil
    end

    it "includes the workflow/step/run revision so the frontend entity store can order/dedupe events against this snapshot" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(workflow: workflow, kind: "implement", position: 0, state: "running")
      run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "running")

      workflow_payload = workflows_payload_for(job).fetch(:workflows).first
      step_payload = workflow_payload.fetch(:steps).first
      run_payload = step_payload.fetch(:runs).first

      expect(workflow_payload.fetch(:entity_revision)).to eq(workflow.reload.entity_revision)
      expect(step_payload.fetch(:entity_revision)).to eq(step.reload.entity_revision)
      expect(run_payload.fetch(:entity_revision)).to eq(run.reload.entity_revision)
    end

    it "serializes planned execution placement for jobs and workflows" do
      job = Factories.job_record(user: user, repository: repo)
      job.update!(
        planned_execution_project_label: "iOS",
        planned_execution_target_label: "//ios:app",
        planned_execution_capabilities: { "os" => [ "macos" ] },
        planned_execution_source: "explicit"
      )
      workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)

      expected = {
        "project_label" => "iOS",
        "target_label" => "//ios:app",
        "capabilities" => { "os" => [ "macos" ] },
        "source" => "explicit"
      }

      expect(payload_for(job).fetch(:job).fetch(:planned_execution)).to eq(expected)
      expect(workflows_payload_for(job).fetch(:workflows).first.fetch(:planned_execution)).to eq(expected)
      expect(workflow.reload.planned_execution_json).to eq(expected)
    end

    it "includes the active work intent in the default job detail payload" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      unit = attach_work_unit(workflow, member_jobs: [ job ], kind: "initial")

      payload = payload_for(job)

      expect(payload.fetch(:current_intent)).to include(
        id: unit.work_intent_id,
        kind: "initial",
        label: "Initial implementation",
        state: "requested",
        scope_type: "job",
        scope_id: job.id,
        execution_label: nil,
        execution_status: "running"
      )
    end

    it "includes the blocked WorkUnit reason as the intent execution label" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "ci_failure", state: "queued")
      unit = attach_work_unit(workflow, member_jobs: [ job ], kind: "ci_failure", state: "blocked", blocked_reason: "admission_control")

      payload = workflows_payload_for(job)

      expect(payload.fetch(:current_intent)).to include(
        id: unit.work_intent_id,
        execution_status: "blocked",
        execution_label: "Admission control"
      )
    end

    it "loads active WorkUnits for desired-work status once" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "ci_failure", state: "queued")
      attach_work_unit(workflow, member_jobs: [ job ], kind: "ci_failure", state: "blocked", blocked_reason: "admission_control")

      queries = capture_sql { expect(workflows_payload_for(job).dig(:current_intent, :execution_status)).to eq("blocked") }
      # The desired-work probe is a narrow projection; `AS t0_r0` marks an
      # eager-load join, which other parts of the payload issue for their own
      # reasons and which this example is not about. Without excluding them the
      # count measures unrelated queries that happen to touch work_units.
      active_intent_unit_queries = queries.select do |sql|
        sql.match?(/FROM [`"]?work_units[`"]?/i) &&
          sql.match?(/work_intent_id/i) &&
          sql.match?(/state/i) &&
          !sql.match?(/ AS t0_r/i)
      end

      expect(active_intent_unit_queries.size).to be <= 1
    end

    it "shares the active WorkUnit member query between active work and work unit lists" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "ci_failure", state: "running")
      attach_work_unit(workflow, member_jobs: [ job ], kind: "ci_failure", state: "running")

      queries = capture_sql { expect(payload_for(job).fetch(:active_work)).to be_present }
      active_member_list_queries = queries.select do |sql|
        sql.match?(/\ASELECT/i) &&
          sql.match?(/FROM [`"]?work_unit_members[`"]?/i) &&
          sql.match?(/JOIN [`"]?work_units[`"]?/i) &&
          sql.match?(/work_unit_members.*job_id/i) &&
          sql.match?(/work_units.*state/i) &&
          sql.match?(/LIMIT/i)
      end

      expect(active_member_list_queries.size).to be <= 1
    end

    it "reuses blocked WorkUnit data instead of issuing a separate blocked ownership probe" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "ci_failure", state: "queued")
      attach_work_unit(workflow, member_jobs: [ job ], kind: "ci_failure", state: "blocked", blocked_reason: "admission_control")

      queries = capture_sql { payload_for(job) }
      blocked_job_id_probes = queries.select do |sql|
        sql.match?(/\ASELECT DISTINCT/i) &&
          sql.match?(/work_unit_members/i) &&
          sql.match?(/job_id/i) &&
          sql.match?(/work_units/i) &&
          sql.match?(/blocked/i)
      end

      expect(blocked_job_id_probes).to be_empty
    end

    it "shares one active Run state query between active and running runtime checks" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      step = workflow.steps.create!(kind: "implement", position: 1, state: "running")
      step.runs.create!(job: job, trigger_kind: "initial", state: "running", agent_provider: "claude")

      queries = capture_sql { expect(payload_for(job).dig(:job, :summary_state)).to eq("running") }
      active_run_state_queries = queries.select do |sql|
        sql.match?(/\ASELECT DISTINCT/i) &&
          sql.match?(/FROM [`"]?runs[`"]?/i) &&
          sql.match?(/state/i) &&
          sql.match?(/job_id/i)
      end

      expect(active_run_state_queries.size).to be <= 1
    end

    it "prefers running WorkUnit attempts over newer blocked attempts in the active work card" do
      job = Factories.job_record(user: user, repository: repo)
      running_workflow = Workflow.create!(job: job, trigger_kind: "ci_failure", state: "running", created_at: 5.minutes.ago)
      running_unit = attach_work_unit(running_workflow, member_jobs: [ job ], kind: "ci_failure", state: "running")
      blocked_workflow = Workflow.create!(job: job, trigger_kind: "rebase", state: "queued")
      blocked_unit = attach_work_unit(blocked_workflow, member_jobs: [ job ], kind: "rebase", state: "blocked", blocked_reason: "resource_safety")

      payload = payload_for(job)

      expect(payload.fetch(:active_work)).to include(
        id: running_unit.id,
        kind: "ci_failure",
        state: "running",
        workflow_id: running_workflow.id
      )
      expect(workflows_payload_for(job).fetch(:work_units).map { |unit| unit[:id] }).to include(blocked_unit.id)
    end

    it "includes a waiting job-scoped intent even when no work unit exists yet" do
      job = Factories.job_record(user: user, repository: repo)
      intent = WorkIntent.create!(
        kind: "initial",
        state: "waiting",
        repository: repo,
        scope_type: "job",
        scope_id: job.id,
        actor: user,
        wait_reason: "dependency",
        wait_details: { "blocked_by_job_ids" => [ 9 ] },
        source_type: "spec"
      )

      payload = payload_for(job)

      expect(payload.fetch(:active_work)).to be_nil
      expect(payload.fetch(:current_intent)).to include(
        id: intent.id,
        kind: "initial",
        label: "Initial implementation",
        state: "waiting",
        wait_reason: "dependency",
        wait_label: "Dependency",
        wait_details: include("blocked_by_job_ids" => [ 9 ]),
        execution_status: "blocked"
      )

      workflows_payload = workflows_payload_for(job)

      expect(workflows_payload.fetch(:current_intent)).to include(
        id: intent.id,
        kind: "initial",
        label: "Initial implementation",
        state: "waiting",
        wait_reason: "dependency",
        wait_label: "Dependency",
        wait_details: include("blocked_by_job_ids" => [ 9 ]),
        execution_status: "blocked"
      )
    end

    it "does not present stale work-unit debug state as current work after a job closes" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "ci_failure", state: "failed")
      attach_work_unit(workflow, member_jobs: [ job ], kind: "ci_failure", state: "failed")
      WorkIntent.create!(
        kind: "ci_failure",
        state: "requested",
        repository: repo,
        scope_type: "job",
        scope_id: job.id,
        actor: user,
        source_type: "spec"
      )
      job.update!(state: "closed", closure_reason: "pr_merged", finished_at: Time.current)

      payload = payload_for(job)
      workflows_payload = workflows_payload_for(job)

      expect(payload.fetch(:current_intent)).to be_nil
      expect(payload.fetch(:active_work)).to be_nil
      expect(payload.fetch(:work_units)).to be_empty
      expect(workflows_payload.fetch(:current_intent)).to be_nil
      expect(workflows_payload.fetch(:work_units)).to be_empty
    end

    it "does not present active-looking WorkUnit state as current work after a job closes" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "ci_failure", state: "running")
      attach_work_unit(workflow, member_jobs: [ job ], kind: "ci_failure", state: "blocked", blocked_reason: "admission_control")
      job.update!(state: "closed", closure_reason: "pr_merged", finished_at: Time.current)

      payload = payload_for(job)

      expect(payload.dig(:job, :summary_state)).to eq("closed")
      expect(payload.fetch(:active_work)).to be_nil
      expect(payload.fetch(:work_units)).to be_empty
    end

    it "includes a waiting epic-scoped intent for member jobs before a work unit exists" do
      epic = Factories.epic(user: user, repository: repo)
      job = Factories.job_record(user: user, repository: repo, epic: epic)
      intent = WorkIntent.create!(
        kind: "merge_train",
        state: "waiting",
        repository: repo,
        scope_type: "epic",
        scope_id: epic.id,
        actor: user,
        wait_reason: "epic_not_ready",
        wait_details: { "pending_job_ids" => [ job.id ] },
        source_type: "spec"
      )

      payload = workflows_payload_for(job)

      expect(payload.fetch(:current_intent)).to include(
        id: intent.id,
        kind: "merge_train",
        label: "Epic merge-train",
        state: "waiting",
        scope_type: "epic",
        scope_id: epic.id,
        wait_reason: "epic_not_ready",
        wait_label: "Epic not ready",
        wait_details: include("pending_job_ids" => [ job.id ]),
        execution_status: "blocked"
      )
    end

    it "includes work units involving the job even when the workflow is attached to another job" do
      epic = Factories.epic(user: user, repository: repo)
      first = Factories.job_record(user: user, repository: repo, epic: epic, issue_number: 101)
      second = Factories.job_record(user: user, repository: repo, epic: epic, issue_number: 102)
      workflow = Workflow.create!(job: first, trigger_kind: "merge_train", state: "running")
      unit = attach_work_unit(workflow, member_jobs: [ first, second ], kind: "merge_train")

      payload = workflows_payload_for(second)

      expect(payload.fetch(:workflows)).to be_empty
      expect(payload.fetch(:work_units)).to contain_exactly(
        include(
          id: unit.id,
          kind: "merge_train",
          label: "Epic merge-train",
          state: "running",
          workflow_id: workflow.id,
          workflow_trigger_kind: "merge_train",
          workflow_state: "running",
          workflow_attached_job_id: first.id,
          member_role: "member",
          scope_type: "epic",
          scope_id: epic.id,
          workflow: nil
        )
      )
    end

    it "labels bundle-backed merge train landing steps as job bundle landings" do
      first = Factories.job_record(user: user, repository: repo, issue_number: 101)
      second = Factories.job_record(user: user, repository: repo, issue_number: 102)
      workflow = Workflow.create!(job: first, trigger_kind: "merge_train", state: "running")
      Step.create!(workflow: workflow, kind: "merge_train_land", position: 1)
      Step.create!(workflow: workflow, kind: "merge_train_land_after_rebase", position: 2)
      attach_work_unit(workflow, member_jobs: [ first, second ], kind: "job_bundle")

      workflow_payload = workflows_payload_for(first).fetch(:workflows).first
      names_by_kind = workflow_payload.fetch(:steps).to_h { |step| [ step.fetch(:kind), step.fetch(:display_name) ] }

      expect(names_by_kind).to include(
        "merge_train_land" => "Land job bundle",
        "merge_train_land_after_rebase" => "Land job bundle after rebase"
      )
    end

    it "humanizes a monorepo grader Step's title from its target label while preserving the exact target id" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      Step.create!(
        workflow: workflow,
        kind: "grader",
        position: 1,
        state: "succeeded",
        details: {
          "name" => "plugins-rails-rspec-focused",
          "target_label" => "//plugins/rails:grade/rspec-focused",
          "command" => "bin/rspec --tag focus",
          "required" => true
        }
      )

      step_payload = workflows_payload_for(job).fetch(:workflows).first.fetch(:steps).first

      expect(step_payload.fetch(:display_name)).to eq("plugins/rails: RSpec Focused")
      expect(step_payload.fetch(:details)).to include(
        "name" => "plugins-rails-rspec-focused",
        "target_label" => "//plugins/rails:grade/rspec-focused"
      )
    end

    it "humanizes a root-level grader Step's title without a package prefix" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      Step.create!(
        workflow: workflow,
        kind: "grader",
        position: 1,
        state: "succeeded",
        details: { "name" => "migration-collisions", "target_label" => "//:grade/migration-collisions" }
      )

      step_payload = workflows_payload_for(job).fetch(:workflows).first.fetch(:steps).first

      expect(step_payload.fetch(:display_name)).to eq("Migration Collisions")
    end

    it "humanizes a preflight grader Step's title the same way as a regular grader Step" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "running")
      Step.create!(
        workflow: workflow,
        kind: "preflight_grader",
        position: 1,
        state: "succeeded",
        details: { "name" => "plugins-rails-rspec-focused", "target_label" => "//plugins/rails:grade/rspec-focused" }
      )

      step_payload = workflows_payload_for(job).fetch(:workflows).first.fetch(:steps).first

      expect(step_payload.fetch(:display_name)).to eq("plugins/rails: RSpec Focused")
    end

    it "prefers an explicit resolved display_name over humanizing the target label" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      Step.create!(
        workflow: workflow,
        kind: "grader",
        position: 1,
        state: "succeeded",
        details: {
          "name" => "plugins-rails-rspec-focused",
          "display_name" => "rails plugin: RSpec (focused)",
          "target_label" => "//plugins/rails:grade/rspec-focused",
          "command" => "bin/rspec --tag focus",
          "required" => true
        }
      )

      step_payload = workflows_payload_for(job).fetch(:workflows).first.fetch(:steps).first

      expect(step_payload.fetch(:display_name)).to eq("rails plugin: RSpec (focused)")
      expect(step_payload.fetch(:details)).to include(
        "name" => "plugins-rails-rspec-focused",
        "target_label" => "//plugins/rails:grade/rspec-focused"
      )
    end

    it "falls back to the flattened grader name when target_label is missing" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      Step.create!(workflow: workflow, kind: "grader", position: 1, state: "succeeded", details: { "name" => "legacy-grader" })

      step_payload = workflows_payload_for(job).fetch(:workflows).first.fetch(:steps).first

      expect(step_payload.fetch(:display_name)).to eq("Legacy Grader")
    end

    it "keeps Epic wording for Epic merge train landing steps" do
      epic = Factories.epic(user: user, repository: repo)
      job = Factories.job_record(user: user, repository: repo, epic: epic, issue_number: 101)
      workflow = Workflow.create!(job: job, trigger_kind: "merge_train", state: "running")
      Step.create!(workflow: workflow, kind: "merge_train_land", position: 1)
      attach_work_unit(workflow, member_jobs: [ job ], kind: "merge_train")

      workflow_payload = workflows_payload_for(job).fetch(:workflows).first
      expect(workflow_payload.fetch(:steps).first.fetch(:display_name)).to eq("Land Epic")
    end

    it "includes parent and preemption relationships for active WorkUnit diagnostics" do
      parent_workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "running")
      parent = attach_work_unit(parent_workflow, member_jobs: [ job ], kind: "auto_merge")
      child_job = Factories.job_record(user: user, repository: repo, issue_number: 102)
      child_workflow = Workflow.create!(job: child_job, trigger_kind: "landing_validation", state: "queued")
      child = attach_work_unit(child_workflow, member_jobs: [ child_job ], kind: "landing_validation", state: "blocked")
      child.update!(
        parent_work_unit: parent,
        preemption_reason: "terminal_parent_work_unit",
        preempted_by_work_unit: parent
      )

      payload = workflows_payload_for(child_job)

      expect(payload.fetch(:work_units)).to contain_exactly(
        include(
          id: child.id,
          parent_work_unit_id: parent.id,
          parent_work_unit_kind: "auto_merge",
          parent_work_unit_label: "Auto-merge",
          preemption_reason: "terminal_parent_work_unit",
          preempted_by_work_unit_id: parent.id,
          preempted_by_work_unit_kind: "auto_merge",
          preempted_by_work_unit_label: "Auto-merge"
        )
      )
    end

    it "renders WorkUnit-owned direct workflows in the regular workflow list without nesting them under WorkUnits" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "running")
      run = Run.create!(
        job: job,
        step: step,
        trigger_kind: "initial",
        agent_provider: "claude",
        state: "running",
        started_at: 2.minutes.ago,
        last_heartbeat_at: 1.minute.ago
      )
      WorkflowWarnings.record!(
        workflow: workflow,
        step: step,
        kind: "grader_side_effect",
        severity: "low",
        title: "needs attention"
      )
      SpawnedProcess.create!(
        kind: "agent",
        command: "claude --print",
        workdir: "/tmp/repo",
        hostname: "worker-1",
        pid: 4321,
        started_at: 1.minute.ago,
        run: run,
        workflow: workflow
      )
      attach_work_unit(workflow, member_jobs: [ job ], kind: "initial")

      payload = workflows_payload_for(job)
      workflow_payload = payload.fetch(:workflows).first
      nested_step = workflow_payload.fetch(:steps).first
      nested_run = nested_step.fetch(:runs).first

      expect(payload.fetch(:workflows).map { |entry| entry[:id] }).to eq([ workflow.id ])
      expect(payload.fetch(:work_units).map { |unit| unit[:workflow] }).to eq([ nil ])
      expect(payload.fetch(:workflows_pagination)).to include(
        total_workflows: 1,
        total_pages: 1,
        first_item: 1,
        last_item: 1
      )
      expect(workflow_payload.fetch(:steps).map { |entry| entry[:kind] }).to include("implement")
      expect(nested_step.fetch(:warnings)).to include(include(kind: "grader_side_effect", title: "needs attention"))
      expect(nested_run).to include(id: run.id, state: "running", can_stop: true)
      expect(nested_run.fetch(:active_process)).to include(
        kind: "agent",
        command: "claude --print",
        hostname: "worker-1",
        pid: 4321
      )
    end

    it "omits historical terminal WorkUnits from the job detail debug panel" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "ci_failure", state: "failed")
      Step.create!(workflow: workflow, kind: "analyze_and_fix", position: 1, state: "failed")
      attach_work_unit(workflow, member_jobs: [ job ], kind: "ci_failure", state: "failed")

      payload = workflows_payload_for(job)

      expect(payload.fetch(:workflows).map { |entry| entry[:id] }).to eq([ workflow.id ])
      expect(payload.fetch(:work_units)).to be_empty
    end

    it "keeps WorkUnit workflow graphs out of the default job detail response" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      Step.create!(workflow: workflow, kind: "implement", position: 1, state: "running")
      attach_work_unit(workflow, member_jobs: [ job ], kind: "initial")

      payload = payload_for(job)

      expect(payload.dig(:active_work, :workflow)).to be_nil
      expect(payload.dig(:work_units, 0, :workflow)).to be_nil
    end

    it "avoids counting preceding workflows for navigation links in the job detail shell" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      Step.create!(workflow: workflow, kind: "implement", position: 1, state: "running")
      attach_work_unit(workflow, member_jobs: [ job ], kind: "initial")

      payload = nil
      queries = capture_sql { payload = payload_for(job) }
      expect(queries.grep(/SELECT COUNT.*FROM ["`]?workflows["`]?.*created_at > /i)).to be_empty

      expect(payload.dig(:workflows_pagination, :total_workflows)).to eq(1)
    end

    it "does not scan all workflow ids to link current-page workflow rows" do
      job = Factories.job_record(user: user, repository: repo)
      51.times do |index|
        workflow = Workflow.create!(
          job: job,
          trigger_kind: "initial",
          state: "succeeded",
          created_at: index.minutes.ago
        )
        Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
      end

      payload = nil
      queries = capture_sql do
        payload = workflows_payload_for(job, params: { workflows_page: 2 })
      end

      expect(payload.dig(:workflows, 0, :path)).to include("workflows_page=2")
      workflow_id_scans = queries.select do |sql|
        sql.match?(/\ASELECT [`"]?workflows[`"]?\.[`"]?id[`"]? FROM [`"]?workflows[`"]?/i) &&
          sql.match?(/WHERE [`"]?workflows[`"]?\.[`"]?job_id[`"]? = /i) &&
          !sql.match?(/[`"]?workflows[`"]?\.[`"]?state[`"]? IN /i)
      end
      expect(workflow_id_scans).to be_empty
    end

    it "loads every workflow step" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      251.times do |index|
        Step.create!(workflow: workflow, kind: "grader", position: index + 1, state: "succeeded")
      end

      payload = workflows_payload_for(job)
      workflow_payload = payload.fetch(:workflows).first

      expect(workflow_payload).to include(
        steps_total: 251,
        steps_displayed: 251,
        steps_truncated: false
      )
      expect(workflow_payload.fetch(:steps).map { |step| step.fetch(:position) }).to eq((1..251).to_a)
    end

    it "renders step state from the latest run projection while preserving drift diagnostics" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "queued")
      Run.create!(
        job: job,
        step: step,
        trigger_kind: "initial",
        agent_provider: "claude",
        state: "running",
        started_at: 2.minutes.ago,
        last_heartbeat_at: 1.minute.ago
      )

      payload = workflows_payload_for(job)
      step_payload = payload.fetch(:workflows).first.fetch(:steps).first

      expect(step_payload).to include(
        kind: "implement",
        state: "running",
        persisted_state: "queued",
        display_status: "running"
      )
    end

    it "exposes whether a step is agentic, mirroring Step#agentic?" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      agentic_step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
      non_agentic_step = Step.create!(workflow: workflow, kind: "prepare", position: 2, state: "succeeded")

      payload = workflows_payload_for(job)
      steps_by_id = payload.fetch(:workflows).first.fetch(:steps).index_by { |step| step.fetch(:id) }

      expect(steps_by_id.fetch(agentic_step.id)).to include(agentic: true)
      expect(steps_by_id.fetch(non_agentic_step.id)).to include(agentic: false)
    end

    it "exposes distributed Step placement, target, worker, admission, source snapshot, command span, and barrier progress" do
      Feature.find_or_create_by!(slug: "distributed_workflow_dag") do |feature|
        feature.category = "Operations"
        feature.name = "Distributed workflow DAG"
      end.update!(enabled: true)
      repo.update!(distributed_workflow_dag_enabled: true)
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running", worker_hostname: "workflow-host", worker_storage_key: "workflow-storage")
      fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 1, state: "succeeded", placement_policy: Step::PlacementPolicy::CONTROL_PLANE)
      collect = Step.create!(workflow: workflow, kind: "grader_collect", position: 4, state: "queued", placement_policy: Step::PlacementPolicy::CONTROL_PLANE)
      snapshot = WorkflowSourceSnapshots.record!(
        workflow: workflow,
        creator_step: fanout,
        source_sha: "a" * 40,
        source_ref: "refs/heads/main",
        tree_sha: "b" * 40
      )
      alpha = Step.create!(
        workflow: workflow,
        kind: "grader",
        position: 2,
        state: "succeeded",
        next_step_id: collect.id,
        depends_on_ids: [ fanout.id ],
        placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
        details: {
          "name" => "alpha",
          "projected_target_label" => "//:grade/alpha",
          "projected_target_fingerprint" => "f" * 64,
          "projected_resource_key" => "target://:grade/alpha",
          "barrier_group" => "workflow:#{workflow.id}:grader_collect",
          "barrier_labels" => [ "grader_collect" ],
          "source_snapshot_id" => snapshot.id,
          "source_snapshot" => {
            "id" => snapshot.id,
            "source_sha" => snapshot.source_sha,
            "source_ref" => snapshot.source_ref,
            "tree_sha" => snapshot.tree_sha
          },
          "immutable_source_checkout" => {
            "worker_hostname" => "worker-alpha",
            "worker_storage_key" => "storage-alpha"
          },
          "prepare_cache" => { "hit" => true, "key" => "prepare-alpha" }
        }
      )
      beta = Step.create!(
        workflow: workflow,
        kind: "grader",
        position: 3,
        state: "queued",
        next_step_id: collect.id,
        depends_on_ids: [ fanout.id ],
        placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
        details: {
          "name" => "beta",
          "projected_target_label" => "//:grade/beta",
          "barrier_labels" => [ "grader_collect" ],
          "source_snapshot_id" => snapshot.id,
          "source_snapshot" => {
            "id" => snapshot.id,
            "source_sha" => snapshot.source_sha,
            "source_ref" => snapshot.source_ref,
            "tree_sha" => snapshot.tree_sha
          }
        }
      )
      collect.update!(depends_on_ids: [ alpha.id, beta.id ])
      alpha_run = Run.create!(job: job, step: alpha, trigger_kind: "initial", agent_provider: "claude", state: "succeeded")
      alpha_run.command_spans.create!(
        job: job,
        workflow: workflow,
        step: alpha,
        sequence: 1,
        name: "alpha",
        command_excerpt: "bin/alpha",
        started_at: 1.minute.ago,
        hostname: "worker-alpha",
        outcome: "succeeded"
      )
      beta_run = Run.create!(
        job: job,
        step: beta,
        trigger_kind: "initial",
        agent_provider: "claude",
        state: "queued"
      )
      workflow.set_artifact!(
        "run_host_admission",
        {
          "reason" => "local_worker_pressure_critical",
          "action" => "defer",
          "worker_hostname" => "worker-beta",
          "worker_storage_key" => "storage-beta",
          "step_id" => beta.id,
          "run_id" => beta_run.id,
          "retry_at" => 30.seconds.from_now.iso8601
        }
      )

      workflow_payload = workflows_payload_for(job).fetch(:workflows).first
      steps = workflow_payload.fetch(:steps).index_by { |entry| entry.fetch(:id) }
      alpha_payload = steps.fetch(alpha.id)
      beta_payload = steps.fetch(beta.id)
      collect_payload = steps.fetch(collect.id)

      expect(alpha_payload.fetch(:placement)).to include(
        policy: "immutable_source_checkout",
        projected_target_label: "//:grade/alpha",
        projected_target_fingerprint: "f" * 64,
        projected_resource_key: "target://:grade/alpha",
        worker_hostname: "worker-alpha",
        worker_storage_key: "storage-alpha",
        worker_key: "storage:storage-alpha",
        prepare_cache: include("hit" => true, "key" => "prepare-alpha"),
        source_snapshot: include(
          "id" => snapshot.id,
          "source_sha" => "a" * 40,
          "source_ref" => "refs/heads/main",
          "tree_sha" => "b" * 40
        )
      )
      expect(alpha_payload.fetch(:dependencies)).to include(
        depends_on_step_ids: [ fanout.id ],
        dependent_step_ids: [ collect.id ],
        barrier_group: "workflow:#{workflow.id}:grader_collect",
        barrier_labels: [ "grader_collect" ]
      )
      expect(alpha_payload.dig(:dependencies, :barrier_progress)).to be_nil
      expect(beta_payload.dig(:dependencies, :barrier_progress)).to be_nil
      expect(alpha_payload.dig(:runs, 0, :command_spans)).to contain_exactly(include(hostname: "worker-alpha", name: "alpha"))
      expect(beta_payload.dig(:placement, :admission)).to include(
        "reason" => "local_worker_pressure_critical",
        "action" => "defer",
        "worker_hostname" => "worker-beta",
        "worker_storage_key" => "storage-beta"
      )
      expect(collect_payload.dig(:dependencies, :barrier_progress)).to include(
        total: 2,
        completed: 1,
        queued: 1,
        succeeded: 1
      )
    end

    it "scopes run-host admission artifacts to the Step that owns the Run" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      alpha = Step.create!(workflow: workflow, kind: "grader", position: 1, state: "queued")
      beta = Step.create!(workflow: workflow, kind: "grader", position: 2, state: "queued")
      Run.create!(job: job, step: alpha, trigger_kind: "initial", agent_provider: "claude", state: "queued")
      beta_run = Run.create!(job: job, step: beta, trigger_kind: "initial", agent_provider: "claude", state: "queued")

      workflow.set_artifact!(
        "run_host_admission",
        {
          "reason" => "host_guarded_run_limit",
          "action" => "defer",
          "hostname" => "worker-beta",
          "step_kind" => "grader",
          "run_id" => beta_run.id,
          "retry_at" => 30.seconds.from_now.iso8601
        }
      )

      workflow_payload = workflows_payload_for(job).fetch(:workflows).first
      steps = workflow_payload.fetch(:steps).index_by { |entry| entry.fetch(:id) }

      expect(steps.fetch(alpha.id).dig(:placement, :admission)).to be_nil
      expect(steps.fetch(beta.id).dig(:placement, :admission)).to include(
        "reason" => "host_guarded_run_limit",
        "action" => "defer",
        "hostname" => "worker-beta",
        "run_id" => beta_run.id
      )
    end

    it "reports binding terms and routed queue for a queued Run and drops them once the Run is terminal" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(workflow: workflow, kind: "grader", position: 1, state: "queued")
      run = Run.create!(job: job, step: step, trigger_kind: "initial", agent_provider: "claude", state: "queued")
      workflow.set_artifact!(
        "run_host_admission",
        {
          "reason" => "host_resource_semaphore_busy", "action" => "defer", "run_id" => run.id,
          "resource_guard_binding_terms" => [ "compute_units" ], "routed_queue" => "runs", "deferral_count" => 4
        }
      )

      queued = workflows_payload_for(job).fetch(:workflows).first.fetch(:steps).first
      expect(queued.dig(:placement, :admission)).to include(
        "reason" => "host_resource_semaphore_busy",
        "resource_guard_binding_terms" => [ "compute_units" ],
        "routed_queue" => "runs",
        "deferral_count" => 4
      )

      run.update!(state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago)

      finished = workflows_payload_for(job).fetch(:workflows).first.fetch(:steps).first
      expect(finished.dig(:placement, :admission)).to be_nil
    end

    it "keeps legacy workflows without WorkUnit ownership in the fallback workflow list" do
      job = Factories.job_record(user: user, repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      Step.create!(workflow: workflow, kind: "implement", position: 1, state: "running")

      payload = workflows_payload_for(job)

      expect(payload.fetch(:work_units)).to be_empty
      expect(payload.fetch(:workflows).map { |entry| entry[:id] }).to eq([ workflow.id ])
    end

    it "keeps terminal WorkUnit-owned workflows in the regular paginated workflow list without duplicating them as attempts" do
      job = Factories.job_record(user: user, repository: repo)
      51.times do |index|
        workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "succeeded", created_at: index.minutes.ago)
        Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
        attach_work_unit(workflow, member_jobs: [ job ], kind: "initial", state: "succeeded")
      end

      payload = workflows_payload_for(job)

      expect(payload.fetch(:work_units)).to be_empty
      expect(payload.fetch(:workflows).size).to eq(App::WorkflowNavigation::PER_PAGE)
      expect(payload.fetch(:workflows_pagination)).to include(total_workflows: 51)
    end

    it "reuses the workflow total for the badge and pagination" do
      job = Factories.job_record(user: user, repository: repo)
      3.times do
        workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "succeeded")
        Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
      end

      queries = capture_sql do
        payload = payload_for(job)
        expect(payload.dig(:job, :workflows_count)).to eq(3)
        expect(payload.dig(:workflows_pagination, :total_workflows)).to eq(3)
      end

      workflow_count_queries = queries.select do |sql|
        sql.match?(/\ASELECT COUNT\(\*\) FROM [`"]workflows[`"] WHERE [`"]workflows[`"]\.[`"]job_id[`"] = /i)
      end
      expect(workflow_count_queries.size).to be <= 1
    end

    it "includes generic WorkflowWarning rows on the owning step, redacted" do
      job = Factories.job_record(repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial")
      step = Step.create!(workflow: workflow, kind: "grader", position: 1)
      pending_warning = WorkflowWarnings.record!(
        workflow: workflow,
        step: step,
        kind: "grader_side_effect",
        severity: "medium",
        title: "leaked https://x-access-token:abc123@github.com/acme/widgets.git",
        evidence: { "command" => "curl https://x-access-token:abc123@github.com/acme/widgets.git" },
        suggested_prompt: "fix it"
      )
      dismissed_warning = WorkflowWarnings.record!(workflow: workflow, step: step, kind: "grader_side_effect", title: "already handled")
      dismissed_warning.dismiss!

      workflow_payload = workflows_payload_for(job).fetch(:workflows).first
      step_payload = workflow_payload.fetch(:steps).first
      warnings_by_id = step_payload[:warnings].index_by { |w| w[:id] }

      expect(step_payload[:warnings].size).to eq(2)
      expect(warnings_by_id[pending_warning.id]).to include(
        kind: "grader_side_effect",
        severity: "medium",
        state: "pending",
        created_job_id: nil
      )
      expect(warnings_by_id[pending_warning.id][:title]).not_to include("abc123")
      expect(warnings_by_id[pending_warning.id][:evidence]["command"]).not_to include("abc123")
      expect(warnings_by_id[dismissed_warning.id][:state]).to eq("dismissed")
    end

    it "serializes all steps and keeps workflow failure classification" do
      job = Factories.job_record(repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")

      5.times do |index|
        state = index.zero? ? "failed" : "succeeded"
        step = Step.create!(
          workflow: workflow,
          kind: "grader",
          position: index + 1,
          state: state,
          finished_at: (5 - index).minutes.ago
        )
        run = Run.create!(
          job: job,
          step: step,
          trigger_kind: "initial",
          agent_provider: "claude",
          state: state,
          finished_at: (5 - index).minutes.ago
        )
        next unless index.zero?

        RunFailureClassification.create!(
          run: run,
          classification: "grader_failure",
          retryable: true,
          confidence: 0.9,
          reason: "rspec failed",
          classified_at: Time.current
        )
      end

      payload = nil
      queries = capture_sql do
        payload = workflows_payload_for(job)
      end
      workflow_payload = payload.fetch(:workflows).first

      expect(workflow_payload).to include(
        steps_total: 5,
        steps_displayed: 5,
        steps_truncated: false
      )
      expect(workflow_payload.fetch(:steps).map { |step| step[:position] }).to eq([ 1, 2, 3, 4, 5 ])
      expect(workflow_payload.dig(:failure_classification, :classification)).to eq("grader_failure")
      step_count_queries = queries.select do |sql|
        sql.match?(/FROM [`"]?steps[`"]?/i) &&
          sql.match?(/GROUP BY [`"]?steps[`"]?.[`"]?workflow_id/i)
      end
      expect(step_count_queries).to be_empty
    end

    it "bounds serialized run history per step while preserving active runs" do
      stub_const("App::JobDetailPayload::WorkflowSerializers::MAX_RUNS_PER_STEP", 2)
      job = Factories.job_record(repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(workflow: workflow, kind: "grader", position: 1, state: "running")

      active_run = Run.create!(
        job: job,
        step: step,
        trigger_kind: "initial",
        agent_provider: "claude",
        state: "running",
        created_at: 10.minutes.ago,
        started_at: 10.minutes.ago
      )
      Run.create!(job: job, step: step, trigger_kind: "initial", agent_provider: "claude", state: "failed", created_at: 8.minutes.ago, finished_at: 8.minutes.ago)
      Run.create!(job: job, step: step, trigger_kind: "initial", agent_provider: "claude", state: "failed", created_at: 6.minutes.ago, finished_at: 6.minutes.ago)
      recent_succeeded = Run.create!(job: job, step: step, trigger_kind: "initial", agent_provider: "claude", state: "succeeded", created_at: 2.minutes.ago, finished_at: 2.minutes.ago)
      recent_failed = Run.create!(job: job, step: step, trigger_kind: "initial", agent_provider: "claude", state: "failed", created_at: 1.minute.ago, finished_at: 1.minute.ago)

      step_payload = workflows_payload_for(job).dig(:workflows, 0, :steps, 0)

      expect(step_payload).to include(
        runs_total: 5,
        runs_displayed: 3,
        runs_truncated: true
      )
      expect(step_payload.fetch(:runs).map { |run| run[:id] }).to eq([ active_run.id, recent_succeeded.id, recent_failed.id ])
    end

    it "reuses the visible-run window query for per-step run totals" do
      job = Factories.job_record(repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(workflow: workflow, kind: "grader", position: 1, state: "running")
      2.times do
        Run.create!(job: job, step: step, trigger_kind: "initial", agent_provider: "claude", state: "queued")
      end

      payload = nil
      queries = capture_sql do
        payload = workflows_payload_for(job)
      end

      expect(payload.dig(:workflows, 0, :steps, 0, :runs_total)).to eq(2)
      run_count_queries = queries.select do |sql|
        sql.match?(/FROM [`"]?runs[`"]?/i) &&
          sql.match?(/GROUP BY [`"]?runs[`"]?.[`"]?step_id/i)
      end
      expect(run_count_queries).to be_empty
    end

    it "does not query command spans or spawned processes once per run" do
      job = Factories.job_record(repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")

      3.times do |index|
        step = Step.create!(workflow: workflow, kind: "grader", position: index, state: "running")
        run = Run.create!(
          job: job,
          step: step,
          trigger_kind: "initial",
          agent_provider: "claude",
          state: "running",
          started_at: (index + 2).minutes.ago
        )
        SpawnedProcess.create!(
          kind: "grader",
          command: "bin/rspec",
          workdir: "/tmp/repo",
          hostname: "worker-#{index}",
          started_at: (index + 1).minutes.ago,
          run: run,
          workflow: workflow
        )
        run.command_spans.create!(
          job: job,
          workflow: workflow,
          step: step,
          sequence: index + 1,
          name: "rspec #{index}",
          command_excerpt: "bin/rspec",
          started_at: (index + 1).minutes.ago,
          hostname: "worker-#{index}"
        )
      end

      queries = capture_sql { payload_for(job) }

      expect(queries.grep(/FROM [`"]?command_spans[`"]? WHERE [`"]?command_spans[`"]?.[`"]?run_id[`"]? =/i)).to be_empty
      expect(queries.grep(/FROM [`"]?spawned_processes[`"]? WHERE [`"]?spawned_processes[`"]?.[`"]?run_id[`"]? =/i)).to be_empty
    end

    it "bounds serialized command span history per visible run" do
      stub_const("App::JobDetailPayload::WorkflowSerializers::MAX_COMMAND_SPANS_PER_RUN", 2)
      job = Factories.job_record(repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(workflow: workflow, kind: "prepare", position: 1, state: "running")
      run = Run.create!(
        job: job,
        step: step,
        trigger_kind: "initial",
        agent_provider: "claude",
        state: "running"
      )

      5.times do |index|
        run.command_spans.create!(
          job: job,
          workflow: workflow,
          step: step,
          sequence: index + 1,
          name: "command #{index + 1}",
          command_excerpt: "bin/command #{index + 1}",
          started_at: (5 - index).minutes.ago,
          finished_at: (5 - index).minutes.ago + 10.seconds,
          outcome: "succeeded"
        )
      end

      run_payload = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0)

      expect(run_payload).to include(
        command_spans_total: 5,
        command_spans_displayed: 2,
        command_spans_truncated: true
      )
      expect(run_payload.fetch(:command_spans).map { |span| span[:sequence] }).to eq([ 4, 5 ])
    end

    it "does not load full run diff text for workflow rows" do
      job = Factories.job_record(repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "succeeded")
      step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
      Run.create!(
        job: job,
        step: step,
        trigger_kind: "initial",
        agent_provider: "claude",
        state: "succeeded",
        agent_diff: "a" * 1024,
        step_agent_diff: "b" * 2048
      )

      queries = []
      payload = nil
      callback = lambda do |_name, _started, _finished, _id, sql_payload|
        next if sql_payload[:cached] || sql_payload[:name] == "SCHEMA"

        queries << sql_payload[:sql]
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        payload = workflows_payload_for(job)
      end

      run_payload = payload.dig(:workflows, 0, :steps, 0, :runs, 0)
      expect(run_payload).to include(
        agent_diff_present: true,
        agent_diff_bytes: 1024,
        step_agent_diff_present: true,
        step_agent_diff_bytes: 2048,
        step_diff_matches_diff: false
      )

      run_selects = queries.select { |sql| sql.match?(/FROM [`"]?runs[`"]?/i) }
      expect(run_selects.grep(/SELECT\s+[`"]?runs[`"]?\.\*/i)).to be_empty
    end

    it "reports zero diff bytes for a Run with no run_diffs row" do
      job = Factories.job_record(repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "succeeded")
      step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
      Run.create!(job: job, step: step, trigger_kind: "initial", agent_provider: "claude", state: "succeeded")

      run_payload = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0)

      expect(run_payload).to include(
        agent_diff_present: false,
        agent_diff_bytes: 0,
        step_agent_diff_present: false,
        step_agent_diff_bytes: 0,
        step_diff_matches_diff: false
      )
    end

    it "serializes the workflows payload without sorting whole Run rows across an id list" do
      job = Factories.job_record(repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "succeeded")
      2.times do |position|
        step = Step.create!(workflow: workflow, kind: "implement", position: position, state: "succeeded")
        Run.create!(job: job, step: step, trigger_kind: "initial", agent_provider: "claude",
                    state: "succeeded", agent_diff: "diff", step_agent_diff: "diff")
      end

      offenders = heavy_sort_statements(tables: %w[runs]) { workflows_payload_for(job) }

      expect(offenders).to be_empty
    end

    it "flags step_diff_matches_diff on a first implement run, where the step diff and full diff cover the same commits" do
      job = Factories.job_record(repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "succeeded")
      step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
      same_diff = "diff --git a/app/models/job.rb b/app/models/job.rb\n" \
        "--- a/app/models/job.rb\n+++ b/app/models/job.rb\n@@ -1 +1 @@\n-old\n+new"
      Run.create!(
        job: job,
        step: step,
        trigger_kind: "initial",
        agent_provider: "claude",
        state: "succeeded",
        agent_diff: same_diff,
        step_agent_diff: same_diff
      )

      run_payload = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0)

      expect(run_payload).to include(
        agent_diff_present: true,
        step_agent_diff_present: true,
        step_diff_matches_diff: true
      )
    end

    it "loads log counts and rate-limit markers with one grouped job log query" do
      job = Factories.job_record(repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "succeeded")
      step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
      run = Run.create!(
        job: job,
        step: step,
        trigger_kind: "initial",
        agent_provider: "claude",
        state: "succeeded"
      )
      JobLog.create!(run: run, sequence: 0, chunk: "started")
      JobLog.create!(run: run, sequence: 1, chunk: "limited", kind: "rate_limited")

      payload = nil
      queries = capture_sql do
        payload = workflows_payload_for(job)
      end

      run_payload = payload.dig(:workflows, 0, :steps, 0, :runs, 0)
      expect(run_payload).to include(job_log_count: 2, rate_limited: true)

      # Only the grouped markers query is in scope. The payload also issues a
      # single COUNT/MAX digest over the Job's logs for cache freshness, which
      # is batched in its own right and not what "one grouped query" is about.
      job_log_queries = queries.select do |sql|
        sql.match?(/FROM [`"]?job_logs[`"]?/i) && sql.match?(/GROUP BY/i)
      end
      expect(job_log_queries.size).to eq(1)
      expect(job_log_queries.first).to include("MAX(sequence)")
      expect(job_log_queries.first).to include("rate_limited")
    end

    it "loads workflow failure classifications in bulk" do
      job = Factories.job_record(repository: repo)
      newest_reason = nil
      workflow_with_multiple_failures_id = nil

      add_failure = lambda do |index|
        workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed", created_at: (3 - index).minutes.ago)
        step = Step.create!(workflow: workflow, kind: "grader", position: 1, state: "failed")
        old_run = Run.create!(
          job: job,
          step: step,
          trigger_kind: "initial",
          agent_provider: "claude",
          state: "failed",
          finished_at: (3 - index).minutes.ago
        )
        RunFailureClassification.create!(
          run: old_run,
          classification: "grader_failure",
          retryable: true,
          confidence: 0.9,
          reason: "rspec failed #{index}",
          classified_at: Time.current
        )
        next unless index == 0

        workflow_with_multiple_failures_id = workflow.id
        newest_run = Run.create!(
          job: job,
          step: step,
          trigger_kind: "initial",
          agent_provider: "claude",
          state: "failed",
          finished_at: 1.minute.ago
        )
        newest_reason = "newest rspec failed"
        RunFailureClassification.create!(
          run: newest_run,
          classification: "grader_failure",
          retryable: true,
          confidence: 0.9,
          reason: newest_reason,
          classified_at: Time.current
        )
      end

      # Repair eligibility looks up the latest failed run once per job.
      # Loading more workflow history must not add lookups per workflow.
      failure_queries = /FROM [`"]?run_failure_classifications\b|FROM [`"]?runs\b.*WHERE .*[`"]?steps[`"]?\.[`"]?workflow_id[`"]? =/im
      2.times(&add_failure)
      baseline = capture_sql { workflows_payload_for(job) }.grep(failure_queries)

      add_failure.call(2)
      payload = nil
      queries = capture_sql { payload = workflows_payload_for(job) }.grep(failure_queries)

      newest_workflow_payload = payload.fetch(:workflows).find { |workflow_payload| workflow_payload[:id] == workflow_with_multiple_failures_id }
      expect(newest_workflow_payload.dig(:failure_classification, :reason)).to eq(newest_reason)
      expect(queries.size).to be <= baseline.size
    end

    it "includes the active spawned process for running runs" do
      job = Factories.job_record(repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(workflow: workflow, kind: "prepare", position: 0, state: "running")
      run = Run.create!(
        job: job,
        step: step,
        trigger_kind: "initial",
        agent_provider: "claude",
        state: "running",
        started_at: 2.minutes.ago,
        last_heartbeat_at: 1.minute.ago
      )
      finished = SpawnedProcess.create!(
        kind: "prepare",
        command: "old command",
        workdir: "/tmp/old",
        hostname: "worker-1",
        started_at: 3.minutes.ago,
        finished_at: 2.minutes.ago,
        run: run,
        workflow: workflow
      )
      active = SpawnedProcess.create!(
        kind: "prepare",
        command: "bundle exec rspec",
        workdir: "/tmp/repo",
        hostname: "worker-2",
        pid: 1234,
        started_at: 1.minute.ago,
        last_chunk_at: 30.seconds.ago,
        wall_timeout_s: 600,
        silent_timeout_s: 120,
        run: run,
        workflow: workflow
      )

      active_process = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0, :active_process)

      expect(active_process).to include(
        id: active.id,
        kind: "prepare",
        command: "bundle exec rspec",
        workdir: "/tmp/repo",
        hostname: "worker-2",
        pid: 1234,
        wall_timeout_s: 600,
        silent_timeout_s: 120
      )
      expect(active_process[:id]).not_to eq(finished.id)
    end

    it "redacts GitHub credentials from active process and worker health process payloads" do
      job = Factories.job_record(repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(workflow: workflow, kind: "prepare", position: 0, state: "running")
      run = Run.create!(
        job: job,
        step: step,
        trigger_kind: "initial",
        agent_provider: "claude",
        state: "running",
        started_at: 2.minutes.ago
      )
      SpawnedProcess.create!(
        kind: "git",
        command: "git fetch https://x-access-token:ghp_jobdetail@github.com/acme/widgets.git",
        workdir: "/tmp/repo",
        hostname: "worker-2",
        pid: 1234,
        started_at: 1.minute.ago,
        run: run,
        workflow: workflow
      )

      payload = workflows_payload_for(job)
      serialized = JSON.generate(payload)
      active_process = payload.dig(:workflows, 0, :steps, 0, :runs, 0, :active_process)

      expect(active_process[:command]).to eq("git fetch https://x-access-token:[REDACTED]@github.com/acme/widgets.git")
      expect(serialized).not_to include("ghp_jobdetail")
      expect(serialized).not_to include("x-access-token:ghp_")
    end

    it "omits per-run worker health correlation from the default workflow payload" do
      job = Factories.job_record(repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "succeeded", worker_hostname: "worker-1")
      step = Step.create!(workflow: workflow, kind: "grader", position: 0, state: "succeeded", details: { "name" => "rspec" })
      Run.create!(
        job: job,
        step: step,
        trigger_kind: "initial",
        agent_provider: "claude",
        state: "succeeded",
        started_at: 10.minutes.ago,
        finished_at: 1.minute.ago
      )
      WorkerHostHealthSample.create!(
        hostname: "worker-1",
        role: "worker",
        version: "abc123",
        observed_at: 5.minutes.ago,
        cpu_pressure_some: 52.0
      )

      run_payload = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0)

      expect(run_payload).not_to have_key(:worker_health_correlation)
    end

    it "serializes only workflow artifact fields needed by the detail UI" do
      job = Factories.job_record(repository: repo)
      Workflow.create!(
        job: job,
        trigger_kind: "initial",
        state: "succeeded",
        artifacts: {
          "summary" => "Done",
          "grader_loop_progress" => { "output" => "large duplicate" },
          "iterations" => [ { "name" => "rspec", "output" => "large" } ],
          "coverage" => {
            "summary" => { "lines_pct" => 90.0 },
            "files" => { "app.rb" => { "lines_pct" => 90.0 } },
            "diff_annotations" => { "app.rb" => { "1" => "covered" } },
            "pr_comment_body" => "large markdown"
          }
        }
      )

      artifacts = workflows_payload_for(job).dig(:workflows, 0, :artifacts)

      expect(artifacts).to include("summary" => "Done")
      expect(artifacts).not_to have_key("grader_loop_progress")
      expect(artifacts).not_to have_key("iterations")
      expect(artifacts.dig("coverage", "summary")).to eq("lines_pct" => 90.0)
      expect(artifacts["coverage"]).not_to have_key("diff_annotations")
      expect(artifacts["coverage"]).not_to have_key("pr_comment_body")
    end

    it "omits raw grader output from step details while preserving display metadata" do
      job = Factories.job_record(repository: repo)
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
      Step.create!(
        workflow: workflow,
        kind: "grader",
        position: 1,
        state: "failed",
        details: {
          "name" => "tests",
          "target_label" => "//:grade/tests",
          "command" => "bin/test",
          "description" => "Runs the test suite",
          "required" => true,
          "output" => "x" * 50_000,
          "output_tail" => "failure details",
          "log_path" => "/tmp/grader.log",
          "log_bytes" => 50_000
        }
      )

      details = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :details)

      expect(details).to include(
        "name" => "tests",
        "target_label" => "//:grade/tests",
        "command" => "bin/test",
        "description" => "Runs the test suite",
        "required" => true
      )
      expect(details).not_to include("output", "output_tail", "log_path", "log_bytes")
    end

    it "preloads workflow work units for merge-train labels" do
      job = Factories.job_record(repository: repo)

      workflows = 2.times.map do |index|
        workflow = Workflow.create!(job: job, trigger_kind: "merge_train", state: "running", created_at: index.minutes.ago)
        Step.create!(workflow: workflow, kind: "merge_train_land", position: 1, state: "queued")
        workflow
      end
      unit = attach_work_unit(workflows.first, member_jobs: [ job ], kind: "job_bundle", state: "running")
      legacy_duplicate_unit(unit, workflows.last)

      queries = capture_sql { workflows_payload_for(job) }
      per_workflow_work_unit_queries = queries.select do |sql|
        sql.match?(/FROM [`"]?work_units[`"]?/i) &&
          sql.match?(/[`"]?workflow_id[`"]? =/i)
      end

      expect(per_workflow_work_unit_queries).to be_empty
    end

    describe "test_failure_summary" do
      def fake_test_evidence_provider(failed_test_cases:)
        Module.new do
          define_singleton_method(:failed_test_cases) { |run:, grader_name:| failed_test_cases }
        end
      end

      def stub_test_evidence_provider(provider)
        allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
        allow(Syrus::PluginRegistry).to receive(:providers_for).with(:test_evidence).and_return([ provider ])
      end

      def failed_grader_run(job, details: {})
        workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
        step = Step.create!(workflow: workflow, kind: "grader", position: 1, state: "failed", details: { "name" => "rspec" }.merge(details))
        Run.create!(job: job, step: step, trigger_kind: "initial", agent_provider: "claude", state: "failed")
      end

      it "includes a bounded failed-test summary for a failed grader run" do
        job = Factories.job_record(repository: repo)
        failed_grader_run(job)
        stub_test_evidence_provider(fake_test_evidence_provider(failed_test_cases: [
          { "suite_name" => "spec/a_spec.rb", "name" => "does a", "file_path" => "spec/a_spec.rb", "identity" => "1" },
          { "suite_name" => "spec/b_spec.rb", "name" => "does b", "file_path" => "spec/b_spec.rb", "identity" => "2" }
        ]))

        summary = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0, :test_failure_summary)

        expect(summary).to include(
          "grader_name" => "rspec",
          "failed_count" => 2,
          "omitted_count" => 0
        )
        expect(summary["failures"].map { |failure| failure["name"] }).to eq([ "does a", "does b" ])
      end

      it "truncates the failure list and reports how many were omitted" do
        job = Factories.job_record(repository: repo)
        failed_grader_run(job)
        failures = (1..7).map { |n| { "suite_name" => "spec/s_spec.rb", "name" => "case #{n}", "identity" => n.to_s } }
        stub_test_evidence_provider(fake_test_evidence_provider(failed_test_cases: failures))

        summary = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0, :test_failure_summary)

        expect(summary["failed_count"]).to eq(7)
        expect(summary["failures"].size).to eq(5)
        expect(summary["omitted_count"]).to eq(2)
      end

      it "explains accepted flaky failures and skipped base-revision comparison" do
        job = Factories.job_record(repository: repo)
        failed_grader_run(job, details: {
          "failures" => "strict",
          "accepted_failure" => { "reason" => "known_flaky_failure" }
        })
        stub_test_evidence_provider(fake_test_evidence_provider(failed_test_cases: [
          { "suite_name" => "spec/a_spec.rb", "name" => "sometimes fails", "identity" => "1" }
        ]))

        summary = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0, :test_failure_summary)

        expect(summary).to include(
          "accepted_failure_reason" => "known_flaky_failure",
          "base_retry_status" => "not_configured"
        )
      end

      # A base retry that declined before running records a result, so the
      # payload's "a result exists, therefore it completed" fallback claimed a
      # comparison the operator never got.
      it "reports a base-revision retry that declined before running as unavailable" do
        job = Factories.job_record(repository: repo)
        failed_grader_run(job, details: {
          "failures" => "allow_inherited",
          "base_retry" => { "strategy" => "plugin" },
          "base_retry_result" => {
            "ran" => false,
            "status" => "unavailable",
            "reason" => "base_retry_focused_command_timed_out"
          }
        })
        stub_test_evidence_provider(fake_test_evidence_provider(failed_test_cases: [
          { "suite_name" => "spec/a_spec.rb", "name" => "fails", "identity" => "1" }
        ]))

        summary = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0, :test_failure_summary)

        expect(summary).to include("base_retry_status" => "unavailable")
      end

      it "is nil when no test_evidence provider has data for the run" do
        job = Factories.job_record(repository: repo)
        failed_grader_run(job)
        stub_test_evidence_provider(fake_test_evidence_provider(failed_test_cases: []))

        summary = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0, :test_failure_summary)

        expect(summary).to be_nil
      end

      it "is nil for a succeeded grader run even when failure data exists" do
        job = Factories.job_record(repository: repo)
        workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "succeeded")
        step = Step.create!(workflow: workflow, kind: "grader", position: 1, state: "succeeded", details: { "name" => "rspec" })
        Run.create!(job: job, step: step, trigger_kind: "initial", agent_provider: "claude", state: "succeeded")
        stub_test_evidence_provider(fake_test_evidence_provider(failed_test_cases: [
          { "suite_name" => "spec/a_spec.rb", "name" => "does a", "identity" => "1" }
        ]))

        summary = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0, :test_failure_summary)

        expect(summary).to be_nil
      end

      it "is nil for a failed non-grader step" do
        job = Factories.job_record(repository: repo)
        workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
        step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "failed")
        Run.create!(job: job, step: step, trigger_kind: "initial", agent_provider: "claude", state: "failed")
        stub_test_evidence_provider(fake_test_evidence_provider(failed_test_cases: [
          { "suite_name" => "spec/a_spec.rb", "name" => "does a", "identity" => "1" }
        ]))

        summary = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0, :test_failure_summary)

        expect(summary).to be_nil
      end
    end

    describe "run can_resume" do
      def failed_run_with_session(job, workflow)
        step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "failed")
        run = Run.create!(
          job: job,
          step: step,
          trigger_kind: "initial",
          agent_provider: "claude",
          state: "failed",
          finished_at: 5.minutes.ago
        )
        ProviderSession.create!(
          resumable: run,
          provider: "claude",
          session_id: "claude-thread",
          transcript_jsonl: "{}\n"
        )
        run
      end

      it "is false when the only workflow is running" do
        job = Factories.job_record(repository: repo, state: "running")
        workflow = Workflow.create!(job:, trigger_kind: "initial", state: "running")
        step = Step.create!(workflow:, kind: "implement", position: 1, state: "running")
        Run.create!(job:, step:, trigger_kind: "initial", state: "running", started_at: Time.current)

        expect(workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0, :can_resume)).to be(false)
      end

      it "keeps session queries constant across failed runs without a captured session" do
        job = Factories.job_record(repository: repo)
        workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed")
        step = Step.create!(workflow:, kind: "implement", position: 1, state: "failed")
        counts = [ 1, 4 ].map do |count|
          (count - step.runs.count).times do
            Run.create!(job:, step:, trigger_kind: "initial", state: "failed", finished_at: 5.minutes.ago)
          end
          queries = ActiveRecord::Base.uncached do
            capture_sql do
              runs = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs)
              expect(runs.pluck(:can_resume)).to eq(Array.new(count, false))
            end
          end
          queries.grep(/FROM [`"]?provider_sessions[`"]?/i).size
        end

        expect(counts.last).to eq(counts.first)
      end

      it "is true for a failed run with a captured session when no other run is active" do
        job = Factories.job_record(repository: repo)
        workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
        failed_run_with_session(job, workflow)

        run_payload = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0)

        expect(run_payload[:can_resume]).to eq(true)
      end

      it "is false once a newer run on the same Job is queued or running" do
        job = Factories.job_record(repository: repo)
        workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
        failed_run_with_session(job, workflow)
        job.runs.create!(trigger_kind: "manual", state: "running", started_at: Time.current)

        run_payload = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0)

        expect(run_payload[:can_resume]).to eq(false)
      end

      it "is false while a WorkUnit-owned workflow is active for the Job" do
        job = Factories.job_record(repository: repo)
        owner = Factories.job_record(repository: repo)
        workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
        failed_run_with_session(job, workflow)
        owner_workflow = Workflow.create!(job: owner, trigger_kind: "merge_train", state: "running")
        attach_work_unit(owner_workflow, member_jobs: [ owner, job ], kind: "merge_train", state: "running")

        run_payload = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0)

        expect(run_payload[:can_resume]).to eq(false)
      end

      it "is false without a captured session even when nothing else is active" do
        job = Factories.job_record(repository: repo)
        workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
        step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "failed")
        Run.create!(
          job: job,
          step: step,
          trigger_kind: "initial",
          agent_provider: "claude",
          state: "failed",
          finished_at: 5.minutes.ago
        )

        run_payload = workflows_payload_for(job).dig(:workflows, 0, :steps, 0, :runs, 0)

        expect(run_payload[:can_resume]).to eq(false)
      end
    end
  end
end
