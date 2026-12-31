require "rails_helper"

RSpec.describe Step do
  let(:job)      { Factories.job_record }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "initial") }

  def build_step(**overrides)
    described_class.new({ workflow: workflow, kind: "implement", position: 0 }.merge(overrides))
  end

  describe "validations" do
    it "accepts every documented kind" do
      Step::KINDS.each_with_index do |k, i|
        expect(build_step(kind: k, position: i)).to be_valid, "expected #{k} to be a valid kind"
      end
    end

    it "rejects unknown kinds" do
      expect(build_step(kind: "vibes")).not_to be_valid
    end

    it "requires non-negative position" do
      expect(build_step(position: -1)).not_to be_valid
    end

    it "accepts every placement policy when distributed workflows are enabled for the repository" do
      Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
      job.repository.update!(distributed_workflow_dag_enabled: true)

      Step::PlacementPolicy::VALUES.each do |placement_policy|
        expect(build_step(placement_policy: placement_policy)).to be_valid,
          "expected #{placement_policy} to be a valid placement policy"
      end
    end

    it "rejects unknown placement policies" do
      expect(build_step(placement_policy: "somewhere_else")).not_to be_valid
    end

    it "rejects non-pinned placement while the distributed workflow gate is off" do
      step = build_step(placement_policy: Step::PlacementPolicy::CONTROL_PLANE)

      expect(step).not_to be_valid
      expect(step.errors).to have_key(:placement_policy)
    end

    it "keeps already-persisted distributed placement rows updatable if the gate later turns off" do
      feature = Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
      job.repository.update!(distributed_workflow_dag_enabled: true)
      step = described_class.create!(
        workflow: workflow,
        kind: "grader_fanout",
        position: 0,
        placement_policy: Step::PlacementPolicy::CONTROL_PLANE
      )

      feature.update!(enabled: false)
      step.position = 1

      expect(step).to be_valid
    end
  end

  describe "#dependencies_settled?" do
    it "does not treat a non-terminal current dependency as settled" do
      dependency = described_class.create!(
        workflow: workflow,
        kind: "grader",
        position: 0,
        state: "running",
        started_at: Time.current
      )
      collect = described_class.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 1,
        depends_on_ids: [ dependency.id ]
      )

      expect(collect.dependencies_settled?(settled_step: dependency)).to be(false)
    end
  end

  describe "#depends_on_steps" do
    # MySQL cannot filesort a row larger than its sort buffer; an ORDER BY
    # here made one oversized grader Step block its collector forever.
    it "loads dependencies without an SQL ORDER BY and returns them by position" do
      late = described_class.create!(workflow: workflow, kind: "grader", position: 2, state: "succeeded")
      early = described_class.create!(workflow: workflow, kind: "grader", position: 1, state: "failed")
      collect = described_class.create!(workflow: workflow, kind: "grader_collect", position: 3, depends_on_ids: [ late.id, early.id ])
      queries = []
      callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?("steps") }

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { expect(collect.depends_on_steps).to eq([ early, late ]) }

      expect(queries).not_to be_empty
      expect(queries).to all(satisfy { |sql| !sql.match?(/ORDER BY/i) })
    end
  end

  describe "details JSON bag" do
    it "seeds an empty hash on new records (MySQL 8 disallows JSON column defaults)" do
      step = described_class.new(workflow: workflow, kind: "implement", position: 0)
      expect(step.details).to eq({})
    end

    it "round-trips arbitrary kind-specific keys" do
      step = described_class.create!(workflow: workflow, kind: "implement", position: 0,
                                     details: { "grader_name" => "rspec", "required" => true })
      expect(step.reload.details).to eq("grader_name" => "rspec", "required" => true)
    end
  end

  describe "placement policy" do
    it "defaults to legacy pinned workflow workspace placement" do
      step = described_class.new(workflow: workflow, kind: "implement", position: 0)

      expect(step.placement_policy).to eq(Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE)
    end

    it "reports whether the distributed workflow DAG gate is enabled for its repository" do
      step = described_class.new(workflow: workflow, kind: "implement", position: 0)
      expect(step.distributed_workflow_dag_enabled?).to eq(false)

      Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
      job.repository.update!(distributed_workflow_dag_enabled: true)

      expect(step.distributed_workflow_dag_enabled?).to eq(true)
    end
  end

  describe "loop iteration columns" do
    it "defaults iteration to 1 and loop_id to nil" do
      step = described_class.create!(workflow: workflow, kind: "implement", position: 0)

      expect(step.iteration).to eq(1)
      expect(step.loop_id).to be_nil
    end

    it "has the loop lookup index" do
      index = ActiveRecord::Base.connection.indexes(:steps).find do |idx|
        idx.columns == %w[ workflow_id loop_id iteration ]
      end

      expect(index).to be_present
    end
  end

  describe "#superseded_try_branch_failure?" do
    def try_chain(land_state:, branch_state:, tail_state:, expanded: true)
      details = expanded ? { "try_branch_expanded" => true } : {}
      land = described_class.create!(workflow: workflow, kind: "merge_train_land", position: 0, details: details)
      branch = described_class.create!(workflow: workflow, kind: "merge_train_rebase", position: 1)
      tail = described_class.create!(workflow: workflow, kind: "merge_train_land_after_rebase", position: 2)
      land.update_columns(state: land_state)
      branch.update_columns(state: branch_state)
      tail.update_columns(state: tail_state)
      land
    end

    it "is false without the marker the dispatcher writes when it expands a branch" do
      land = try_chain(land_state: "failed", branch_state: "succeeded", tail_state: "queued", expanded: false)

      expect(land.superseded_try_branch_failure?).to eq(false)
    end

    # The recovery branch ran and the chain still has a step to run, which is
    # the state a merge train is in while its rebased integration branch
    # waits to land.
    it "is true while the branch has run and the chain still has somewhere to go" do
      land = try_chain(land_state: "failed", branch_state: "succeeded", tail_state: "queued")

      expect(land.superseded_try_branch_failure?).to eq(true)
    end

    # An ordinary failure sits in front of a tail that never started. That is
    # the orphaned failure the reconciler is for, and the marker alone must
    # not disguise it.
    it "is false when nothing after it ever started" do
      land = try_chain(land_state: "failed", branch_state: "queued", tail_state: "queued")

      expect(land.superseded_try_branch_failure?).to eq(false)
    end

    it "is false once everything after it is terminal" do
      land = try_chain(land_state: "failed", branch_state: "succeeded", tail_state: "failed")

      expect(land.superseded_try_branch_failure?).to eq(false)
    end
  end

  describe "#agentic?" do
    it "is true for kinds that spawn an agent" do
      %w[ implement summarize respond summarize_amend analyze_and_fix agent_rebase landing_fix coding_handoff_fix local_mode_handoff_fix merge_train_reconcile manual ].each do |k|
        expect(build_step(kind: k).agentic?).to be(true), "expected #{k} to be agentic"
      end
    end

    it "is false for kinds that just run service code" do
      %w[ pr_open push auto_rebase force_push ].each do |k|
        expect(build_step(kind: k).agentic?).to be(false), "expected #{k} to be non-agentic"
      end
    end
  end

  describe "AASM state machine" do
    let(:step) { described_class.create!(workflow: workflow, kind: "implement", position: 0) }

    it "starts queued" do
      expect(step.state).to eq("queued")
    end

    it "queued → running stamps started_at" do
      freeze_time do
        step.start!
        step.save!
        expect(step.started_at).to eq(Time.current)
      end
    end

    it "running → succeeded stamps finished_at" do
      step.start!
      freeze_time do
        step.succeed!
        step.save!
        expect(step.finished_at).to eq(Time.current)
      end
    end

    it "queued → skipped stamps finished_at" do
      freeze_time do
        step.skip!
        step.save!
        expect(step.state).to eq("skipped")
        expect(step.finished_at).to eq(Time.current)
      end
    end
  end

  describe "linear chain navigation" do
    let!(:step_a) { described_class.create!(workflow: workflow, kind: "implement", position: 0) }
    let!(:step_b) { described_class.create!(workflow: workflow, kind: "summarize", position: 1) }
    let!(:step_c) { described_class.create!(workflow: workflow, kind: "pr_open",   position: 2) }

    before do
      step_a.update!(next_step_id: step_b.id)
      step_b.update!(next_step_id: step_c.id)
    end

    it "exposes next_step" do
      expect(step_a.next_step).to eq(step_b)
      expect(step_b.next_step).to eq(step_c)
      expect(step_c.next_step).to be_nil
    end

    it "exposes previous_step" do
      expect(step_b.previous_step).to eq(step_a)
      expect(step_c.previous_step).to eq(step_b)
      expect(step_a.previous_step).to be_nil
    end
  end

  describe "advancement on succeed" do
    it "dispatches the next step on success" do
      step = described_class.create!(workflow: workflow, kind: "implement", position: 0)
      following = described_class.create!(workflow: workflow, kind: "summarize", position: 1, depends_on_ids: [ step.id ])
      step.update!(next_step: following)
      workflow.start!
      step.start!

      expect { step.succeed! }.to change { following.runs.exists?(state: "queued") }.from(false).to(true)
    end

    it "keeps the next step waiting when the current step starts" do
      step = described_class.create!(workflow: workflow, kind: "implement", position: 0)
      following = described_class.create!(workflow: workflow, kind: "summarize", position: 1, depends_on_ids: [ step.id ])
      step.update!(next_step: following)
      workflow.start!
      step.start!

      expect(following.runs).to be_empty
      expect(workflow.reload).to be_running
    end
  end

  describe "cancellation cascade" do
    let!(:step_a) { described_class.create!(workflow: workflow, kind: "implement", position: 0) }
    let!(:step_b) { described_class.create!(workflow: workflow, kind: "summarize", position: 1) }
    let!(:step_c) { described_class.create!(workflow: workflow, kind: "pr_open",   position: 2) }

    before do
      step_a.update!(next_step_id: step_b.id)
      step_b.update!(next_step_id: step_c.id)
      workflow.update!(state: "running", started_at: 1.minute.ago)
    end

    it "cancels downstream queued steps when a running step is cancelled outside an orchestration" do
      step_a.start!
      step_a.save!

      step_a.cancel!
      step_a.save!

      expect(step_b.reload.state).to eq("cancelled")
      expect(step_c.reload.state).to eq("cancelled")
      expect(step_b.cancellation_reason).to eq("upstream_step_cancelled")
      expect(step_b.details).to include(
        "cancelled_source_step_id" => step_a.id,
        "cancelled_source_step_kind" => "implement"
      )
    end

    it "logs one structured event for the full downstream cascade" do
      messages = []
      allow(Rails.logger).to receive(:info).and_wrap_original do |method, message|
        messages << message
        method.call(message)
      end

      step_a.cancel!
      step_a.save!

      cascades = messages.filter_map do |message|
        JSON.parse(message)
      rescue JSON::ParserError
        nil
      end.select { |payload| payload["event"] == "step_cancellation_cascade" }
      expect(cascades).to contain_exactly(include(
        "workflow_id" => workflow.id,
        "source_step_id" => step_a.id,
        "reason" => "upstream_step_cancelled",
        "cancelled_step_count" => 2,
        "code_path" => "Steps::LifecyclePropagation#cancelled!"
      ))
    end

    it "attributes and logs a blocked-source cascade as blocked" do
      messages = []
      allow(Rails.logger).to receive(:info).and_wrap_original do |method, message|
        messages << message
        method.call(message)
      end

      step_a.block!
      step_a.save!

      expect(step_b.reload.cancellation_reason).to eq("upstream_step_blocked")
      expect(step_b.details).to include(
        "cancelled_reason" => "upstream_step_blocked",
        "cancelled_source_step_id" => step_a.id,
        "cancelled_source_step_kind" => "implement"
      )
      cascades = messages.filter_map do |message|
        next unless message.is_a?(String)

        JSON.parse(message)
      rescue JSON::ParserError
        nil
      end.select { |payload| payload["event"] == "step_cancellation_cascade" }
      expect(cascades).to contain_exactly(include(
        "source_step_id" => step_a.id,
        "reason" => "upstream_step_blocked",
        "cancelled_step_count" => 2,
        "code_path" => "Steps::LifecyclePropagation#blocked!"
      ))
    end

    it "keeps suppression through an enclosing transaction's commit callbacks" do
      described_class.transaction do
        described_class.suppress_cancel_cascade do
          step_a.cancel!
          step_a.save!
        end
        expect(step_b.reload).to be_queued
      end

      expect(step_b.reload).to be_queued
      expect(step_c.reload).to be_queued
      expect(workflow.reload).to be_running
    end

    it "cancels the workflow when no active steps remain" do
      step_a.cancel!
      step_a.save!

      expect(workflow.reload.state).to eq("cancelled")
    end

    it "leaves later steps queued when a future step is skipped" do
      step_b.skip!
      step_b.save!

      expect(step_c.reload.state).to eq("queued")
      expect(workflow.reload.state).to eq("running")
    end

    it "is idempotent — cascading a step that's already past doesn't re-cancel terminal steps" do
      step_c.update!(state: "succeeded")
      step_a.cancel!
      step_a.save!

      expect(step_b.reload.state).to eq("cancelled")
      expect(step_c.reload.state).to eq("succeeded")
    end

    it "ignores stale failed-step propagation after retry recovery has reopened the step" do
      step_a.update_columns(state: "queued", started_at: nil, finished_at: nil)

      Steps::LifecyclePropagation.failed!(step_a)

      expect(step_b.reload.state).to eq("queued")
      expect(step_c.reload.state).to eq("queued")
      expect(workflow.reload.state).to eq("running")
    end

    it "ignores stale cancelled-step propagation after retry recovery has reopened the step" do
      step_a.update_columns(state: "queued", started_at: nil, finished_at: nil)

      Steps::LifecyclePropagation.cancelled!(step_a)

      expect(step_b.reload.state).to eq("queued")
      expect(step_c.reload.state).to eq("queued")
      expect(workflow.reload.state).to eq("running")
    end

    it "still fires when Workflow#cancel cascades but doesn't reactivate the cascade chain" do
      expect { workflow.cancel!; workflow.save! }.not_to raise_error
      expect(step_a.reload.state).to eq("cancelled")
      expect(step_b.reload.state).to eq("cancelled")
      expect(step_c.reload.state).to eq("cancelled")
      expect(workflow.reload.state).to eq("cancelled")
    end
  end

  describe "#upstream_session_id" do
    let!(:step_a) { described_class.create!(workflow: workflow, kind: "implement", position: 0) }
    let!(:step_b) { described_class.create!(workflow: workflow, kind: "summarize", position: 1) }
    before { step_a.update!(next_step_id: step_b.id) }

    it "returns nil when there's no upstream step" do
      expect(step_a.upstream_session_id).to be_nil
    end

    it "returns nil when the upstream step hasn't succeeded yet" do
      expect(step_b.upstream_session_id).to be_nil
    end

    it "returns the latest succeeded run's provider_session.session_id" do
      step_a.update!(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      run = Run.create!(job: job, step: step_a, trigger_kind: "initial", state: "succeeded")
      ProviderSession.create!(resumable: run, session_id: "S-upstream", transcript_jsonl: "x")
      expect(step_b.upstream_session_id).to eq("S-upstream")
    end

    it "walks back past succeeded non-agentic steps to the latest agent session" do
      grade = described_class.create!(workflow: workflow, kind: "grade", position: 1)
      summarize = described_class.create!(workflow: workflow, kind: "summarize", position: 2)
      step_a.update!(next_step_id: grade.id, state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      grade.update!(next_step_id: summarize.id, state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      run = Run.create!(job: job, step: step_a, trigger_kind: "retry", state: "succeeded")
      ProviderSession.create!(resumable: run, session_id: "S-implement", transcript_jsonl: "x")

      expect(summarize.upstream_session_id).to eq("S-implement")
    end

    it "returns nil when an intervening upstream step has not succeeded" do
      grade = described_class.create!(workflow: workflow, kind: "grade", position: 1)
      summarize = described_class.create!(workflow: workflow, kind: "summarize", position: 2)
      step_a.update!(next_step_id: grade.id, state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      grade.update!(next_step_id: summarize.id)
      run = Run.create!(job: job, step: step_a, trigger_kind: "retry", state: "succeeded")
      ProviderSession.create!(resumable: run, session_id: "S-implement", transcript_jsonl: "x")

      expect(summarize.upstream_session_id).to be_nil
    end
  end
end
