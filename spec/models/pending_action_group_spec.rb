require "rails_helper"

RSpec.describe PendingActionGroup do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def closed_job(**attrs)
    Factories.job_record(**{ repository: repository, state: "closed" }.merge(attrs))
  end

  def open_job(**attrs)
    Factories.job_record(**{ repository: repository, state: "queued" }.merge(attrs))
  end

  def reopen_job_members(*jobs)
    jobs.map { |job| { action: "reopen_job", payload: { "job_id" => job.id } } }
  end

  describe ".create_with_members!" do
    it "creates a group linking every member pending action by group id" do
      job_one = closed_job
      job_two = closed_job

      group = PendingActionGroup.create_with_members!(
        chat_session: chat_session,
        member_attributes: reopen_job_members(job_one, job_two)
      )

      expect(group).to be_persisted
      expect(group).to be_pending
      expect(group.chat_pending_actions.pluck(:pending_action_group_id).uniq).to eq([ group.id ])
      expect(group.chat_pending_actions.map(&:payload).map { |p| p["job_id"] }).to contain_exactly(job_one.id, job_two.id)
    end

    it "raises without creating anything when member_attributes is empty" do
      expect {
        PendingActionGroup.create_with_members!(chat_session: chat_session, member_attributes: [])
      }.to raise_error(ArgumentError)

      expect(PendingActionGroup.count).to eq(0)
    end

    it "rolls back the whole group when a member fails to validate" do
      job = closed_job

      expect {
        PendingActionGroup.create_with_members!(
          chat_session: chat_session,
          member_attributes: [
            { action: "reopen_job", payload: { "job_id" => job.id } },
            { action: "reopen_job", payload: {} } # missing job_id
          ]
        )
      }.to raise_error(ActiveRecord::RecordInvalid)

      expect(PendingActionGroup.count).to eq(0)
      expect(ChatPendingAction.count).to eq(0)
    end
  end

  describe "#confirm_all!" do
    it "applies every member action and reports success for each" do
      job_one = closed_job
      job_two = closed_job
      group = PendingActionGroup.create_with_members!(
        chat_session: chat_session,
        member_attributes: reopen_job_members(job_one, job_two)
      )

      result = group.confirm_all!(user: user)

      expect(result).to be_all_succeeded
      expect(result.successes.map(&:pending_action)).to match_array(group.chat_pending_actions)
      expect(result.failures).to be_empty
      expect(job_one.reload).to be_open
      expect(job_two.reload).to be_open
      expect(group.reload).to be_confirmed
      expect(group.chat_pending_actions.pluck(:state).uniq).to eq([ "confirmed" ])
    end

    it "emits one group outcome chat turn for a multi-member confirmation" do
      job_one = closed_job
      job_two = closed_job
      group = PendingActionGroup.create_with_members!(
        chat_session: chat_session,
        member_attributes: reopen_job_members(job_one, job_two)
      )

      expect {
        group.confirm_all!(user: user)
      }.to change { chat_session.messages.where(role: "system").count }.by(1)
        .and have_enqueued_job(ChatTurnJob).with(chat_session.id, kind_of(Integer)).once

      expect(chat_session.messages.order(:created_at, :id).last.content).to include(
        "source" => "pending_action_group_notification",
        "outcome" => "confirmed",
        "text" => "Batch result: 2 applied, 0 skipped/ineligible, 0 failed."
      )
    end

    it "reports a failing member without blocking the others from applying" do
      succeeding_job = closed_job
      failing_job = closed_job
      failure = ArgumentError.new("Reopen failed")
      allow_any_instance_of(Job).to receive(:reopen!).and_wrap_original do |original, *args|
        raise failure if original.receiver == failing_job

        original.call(*args)
      end
      group = PendingActionGroup.create_with_members!(
        chat_session: chat_session,
        member_attributes: reopen_job_members(succeeding_job, failing_job)
      )

      result = group.confirm_all!(user: user)

      expect(result.any_failed?).to be true
      expect(result.successes.sole.pending_action.payload["job_id"]).to eq(succeeding_job.id)
      expect(result.failures.sole.pending_action.payload["job_id"]).to eq(failing_job.id)
      expect(result.failures.sole.error).to eq(failure.message)

      expect(succeeding_job.reload).to be_open
      expect(failing_job.reload.state).to eq("closed") # unchanged -- reopen never applied

      # The group itself always reaches "confirmed" -- per-item outcomes
      # live on the member results/pending actions, not on the group state.
      expect(group.reload).to be_confirmed

      by_job_id = group.chat_pending_actions.index_by { |pa| pa.payload["job_id"] }
      expect(by_job_id[succeeding_job.id]).to be_confirmed
      expect(by_job_id[failing_job.id]).to be_failed
      expect(by_job_id[failing_job.id].execution_error_code).to eq(failure.class.name)
      expect(by_job_id[failing_job.id].execution_error).to include(failure.message)
    end

    it "aggregates applied, skipped or ineligible, and failed members separately" do
      jobs = 3.times.map { closed_job }
      group = PendingActionGroup.create_with_members!(
        chat_session: chat_session,
        member_attributes: reopen_job_members(*jobs)
      )
      applied, skipped, failed = group.chat_pending_actions.order(:id).to_a
      applied.update!(state: "confirmed", execution_status: "applied")
      skipped.update!(state: "confirmed", execution_status: "no_longer_eligible")
      failed.update!(state: "confirmed", execution_status: "partial", execution_error: "audit persistence failed")

      expect(group.confirmed_notice).to eq(
        "Batch result: 1 applied, 1 skipped/ineligible, 1 failed.\n" \
        "Failed: Reopen #{jobs.third.slug} — audit persistence failed"
      )
      expect(applied.group_outcome).to eq("applied")
      expect(skipped.group_outcome).to eq("skipped")
      expect(failed.group_outcome).to eq("failed")

      skipped.update!(state: "failed", execution_status: "rejected", execution_error: "state changed")
      failed.update!(state: "failed", execution_status: "failed", execution_error: "worker error")
      expect(skipped.group_outcome).to eq("skipped")
      expect(failed.group_outcome).to eq("failed")
    end

    it "only confirms members still in the pending state" do
      job_one = closed_job
      job_two = closed_job
      group = PendingActionGroup.create_with_members!(
        chat_session: chat_session,
        member_attributes: reopen_job_members(job_one, job_two)
      )
      already_cancelled = group.chat_pending_actions.first
      already_cancelled.cancel!(user: user)

      result = group.confirm_all!(user: user)

      expect(result.member_results.sole.pending_action).to eq(group.chat_pending_actions.where.not(id: already_cancelled.id).sole)
      expect(already_cancelled.reload).to be_cancelled
    end

    it "does not re-confirm an already confirmed group" do
      job = closed_job
      group = PendingActionGroup.create_with_members!(
        chat_session: chat_session,
        member_attributes: reopen_job_members(job)
      )
      group.confirm_all!(user: user)

      expect(group.confirm_all!(user: user)).to be false
    end
  end

  describe "#reject_all!" do
    it "discards every member action without applying any" do
      job_one = closed_job
      job_two = closed_job
      group = PendingActionGroup.create_with_members!(
        chat_session: chat_session,
        member_attributes: reopen_job_members(job_one, job_two)
      )

      expect(group.reject_all!).to be true
      expect(group.reload).to be_rejected
      expect(group.chat_pending_actions.pluck(:state).uniq).to eq([ "rejected" ])
      expect(job_one.reload).to be_closed
      expect(job_two.reload).to be_closed
    end

    it "does not let another user reject the group" do
      job = closed_job
      group = PendingActionGroup.create_with_members!(
        chat_session: chat_session,
        member_attributes: reopen_job_members(job)
      )

      expect { group.reject_all!(user: Factories.user) }.to raise_error(ActiveRecord::RecordNotFound)
      expect(group.reload).to be_pending
      expect(group.chat_pending_actions.first).to be_pending
    end

    it "does not reject an already rejected group" do
      job = closed_job
      group = PendingActionGroup.create_with_members!(
        chat_session: chat_session,
        member_attributes: reopen_job_members(job)
      )
      group.reject_all!

      expect(group.reject_all!).to be false
    end
  end

  describe "#dismiss!" do
    it "hides a resolved group without changing member outcomes" do
      job = closed_job
      group = PendingActionGroup.create_with_members!(
        chat_session: chat_session,
        member_attributes: reopen_job_members(job)
      )
      group.confirm_all!(user: user)
      outcome_message = group.reload.outcome_message
      queued_turns = ActiveJob::Base.queue_adapter.enqueued_jobs.count { |queued| queued[:job] == ChatTurnJob }

      expect(group.dismiss!).to be true
      expect(group.dismiss!).to be true
      expect(group.reload).to be_confirmed
      expect(group.dismissed_at).to be_present
      expect(group.outcome_message).to eq(outcome_message)
      expect(ActiveJob::Base.queue_adapter.enqueued_jobs.count { |queued| queued[:job] == ChatTurnJob }).to eq(queued_turns)
      expect(group.chat_pending_actions.first).to be_confirmed
    end

    it "does not dismiss an unresolved group" do
      job = closed_job
      group = PendingActionGroup.create_with_members!(
        chat_session: chat_session,
        member_attributes: reopen_job_members(job)
      )

      expect(group.dismiss!).to be false
      expect(group.reload).to be_pending
    end
  end
end
