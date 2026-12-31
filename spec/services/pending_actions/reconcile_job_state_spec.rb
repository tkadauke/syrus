require "rails_helper"

RSpec.describe PendingActions::ReconcileJobState do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:admin_repository) { Factories.repository(user: admin) }

  def build_job(state, **attrs)
    Factories.job_record(state: state, repository: admin_repository, user: admin, **attrs)
  end

  def terminal_workflow_for(job, state: "succeeded")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", agent_provider: "claude")
    workflow.update_columns(state: state, finished_at: Time.current)
    workflow
  end

  def pending_action_for(user, repository, reason: "operator repair", **payload)
    chat_session = ChatSession.create!(user: user, repository: repository)
    chat_session.pending_actions.create!(
      action: "reconcile_job_state",
      requested_by: "agent",
      reason: reason,
      payload: payload
    )
  end

  it "requires the acting user to be an admin" do
    Factories.user(admin: true) # the DB's first-ever user is auto-promoted to admin; seed one so `member` below isn't it
    member = Factories.user
    member_repository = Factories.repository(user: member)
    job = Factories.job_record(state: "failed", repository: member_repository, user: member)
    terminal_workflow_for(job)
    action = pending_action_for(member, member_repository, "job_id" => job.id, "mode" => "auto")

    expect { action.confirm!(user: member) }.to raise_error(ArgumentError)
  end

  it "rejects an invalid mode at validation time" do
    job = build_job("failed")

    expect { pending_action_for(admin, admin_repository, "job_id" => job.id, "mode" => "bogus") }
      .to raise_error(ActiveRecord::RecordInvalid) { |error| expect(error.record.errors[:payload]).to be_present }
  end

  it "requires job_id and a reason" do
    expect { pending_action_for(admin, admin_repository, reason: "", "job_id" => nil, "mode" => "auto") }
      .to raise_error(ActiveRecord::RecordInvalid) { |error|
        expect(error.record.errors.attribute_names).to include(:payload, :reason)
      }
  end

  describe "auto mode" do
    it "rejects creation when no state-drift plan applies" do
      job = build_job("implemented")
      terminal_workflow_for(job)

      expect {
        pending_action_for(admin, admin_repository, "job_id" => job.id, "mode" => "auto")
      }.to raise_error(ActiveRecord::RecordInvalid) { |error| expect(error.record.errors[:payload]).to be_present }
    end

    [ false, true ].each do |in_epic|
      it "cancels active work on a closed Job #{in_epic ? 'with' : 'without'} an Epic through the real reconciler" do
        job = Factories.job(user: admin, repository: admin_repository, agent_provider: "claude")
        job.update_columns(epic_id: Factories.epic(repository: admin_repository).id) if in_epic
        run = job.initial_run
        workflow = run.workflow
        step = run.step
        workflow.update_columns(state: "running", started_at: 5.minutes.ago)
        step.update_columns(state: "running", started_at: 5.minutes.ago)
        run.update_columns(state: "running", started_at: 5.minutes.ago, last_heartbeat_at: 1.minute.ago)
        job.update_columns(state: "closed", finished_at: 2.minutes.ago, closure_reason: "operator_cancelled")
        action = pending_action_for(admin, admin_repository, "job_id" => job.id, "mode" => "auto")

        expect(action.confirm!(user: admin)).to be true

        expect(workflow.reload).to be_cancelled
        expect(run.reload).to be_cancelled
        expect(action.reload).to be_confirmed
        expect(action.result).to eq(job.reload)
      end
    end
  end

  describe "mark_implemented_from_ready_pr mode" do
    it "transitions the Job through the real, unstubbed JobStateRepair" do
      job = build_job("running", pr_number: 1)
      terminal_workflow_for(job)
      action = pending_action_for(admin, admin_repository, "job_id" => job.id, "mode" => "mark_implemented_from_ready_pr")

      expect(action.confirm!(user: admin)).to be true

      expect(job.reload.state).to eq("implemented")
      expect(action.reload.result).to eq(job)
    end

    it "refuses the card before persistence when the Job has no PR recorded" do
      job = build_job("running")
      terminal_workflow_for(job)

      expect {
        pending_action_for(admin, admin_repository, "job_id" => job.id, "mode" => "mark_implemented_from_ready_pr")
      }.to raise_error(ActiveRecord::RecordInvalid) { |error| expect(error.record.errors[:payload]).to be_present }
    end
  end

  describe "mark_failed mode" do
    it "transitions the Job through the real, unstubbed JobStateRepair" do
      job = build_job("running")
      terminal_workflow_for(job)
      action = pending_action_for(admin, admin_repository, "job_id" => job.id, "mode" => "mark_failed")

      expect(action.confirm!(user: admin)).to be true

      expect(job.reload.state).to eq("failed")
    end

    it "audits against the most recently created Run, not merely the first one found" do
      job = build_job("running")
      terminal_workflow_for(job)
      older = Run.create!(job: job, user: job.user, trigger_kind: "initial", agent_provider: "claude", state: "succeeded")
      older.update_columns(created_at: 10.minutes.ago)
      newer = Run.create!(job: job, user: job.user, trigger_kind: "initial", agent_provider: "claude", state: "succeeded", finished_at: 1.minute.ago)
      action = pending_action_for(admin, admin_repository, "job_id" => job.id, "mode" => "mark_failed")

      expect(action.confirm!(user: admin)).to be true

      expect(JobLog.where(run: newer).pluck(:chunk)).to include(a_string_matching(/reconciled Job state running -> failed/))
      expect(JobLog.where(run: older)).to be_empty
    end

    it "cancels as moot when the transition becomes unavailable before confirmation" do
      job = build_job("running")
      terminal_workflow_for(job)
      action = pending_action_for(admin, admin_repository, "job_id" => job.id, "mode" => "mark_failed")
      job.update_columns(state: "implemented")

      expect { action.confirm!(user: admin) }
        .to raise_error(PendingActions::PreconditionMoot)
      expect(action.reload).to have_attributes(
        state: "cancelled", execution_status: "moot", execution_error_code: "reconcile_unavailable"
      )
    end
  end

  describe "mark_queued mode" do
    it "transitions the Job through the real, unstubbed JobStateRepair" do
      job = build_job("failed")
      terminal_workflow_for(job, state: "failed")
      action = pending_action_for(admin, admin_repository, "job_id" => job.id, "mode" => "mark_queued")

      expect(action.confirm!(user: admin)).to be true

      expect(job.reload.state).to eq("queued")
    end
  end
end
