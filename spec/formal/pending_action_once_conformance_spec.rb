require "rails_helper"

# Conformance for PendingActionOnce: real ChatPendingAction methods run on
# separate database connections. The command itself is replaced at its effect
# boundary so the spec can count dispatches without cancelling a real Job.
RSpec.describe "PendingActionOnce model conformance", :ci_only do
  self.use_transactional_tests = false

  let(:email) { "pending-action-once-#{SecureRandom.hex(6)}@example.com" }
  let(:user) { User.create!(email_address: email, password: "supersecret") }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }
  let(:job) { Factories.job(repository: repository) }

  def pending_action
    chat_session.pending_actions.create!(action: "poll_job_feedback", payload: { "job_id" => job.id })
  end

  after do
    complete_memory_offboarding!(User.find_by(email_address: email)) if User.exists?(email_address: email)
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "lets only one of two confirmation workers run the effect" do
    action = pending_action
    expect(action.start_confirmation!(status: "queued", step: "Waiting...")).to be(true)
    effects = Queue.new

    allow_any_instance_of(PendingActions::PollJobFeedback).to receive(:execute) do
      effects << :ran
      nil
    end

    results = Queue.new
    callers = 2.times.map do
      lambda do |barrier|
        barrier.wait(:workers_ready)
        results << ChatPendingAction.find(action.id).execute_confirmation!
      end
    end

    run_concurrent_writers(callers)

    expect(2.times.map { results.pop }).to contain_exactly(true, false)
    expect(effects.size).to eq(1)
    expect(action.reload).to be_confirmed
    expect(action.execution_status).to eq("applied")
    expect(action.execute_confirmation!).to be(false)
    expect(effects.size).to eq(1)
  end

  it "records a late completion when the reaper runs after the real effect returns" do
    action = pending_action
    action.start_confirmation!(status: "queued", step: "Waiting...")
    effect_returned = Queue.new
    permit_persistence = Queue.new
    results = Queue.new

    allow_any_instance_of(PendingActions::PollJobFeedback).to receive(:execute) do
      ChatPendingAction.where(id: action.id).update_all(
        updated_at: (ChatPendingAction::CONFIRMATION_STALL_GRACE + 1.minute).ago
      )
      effect_returned << :returned
      permit_persistence.pop
      nil
    end

    callers = [
      lambda do |barrier|
        barrier.wait(:outcome_race)
        results << ChatPendingAction.find(action.id).execute_confirmation!
      end,
      lambda do |barrier|
        barrier.wait(:outcome_race)
        effect_returned.pop
        results << ChatPendingAction.find(action.id).fail_stalled_confirmation!
        permit_persistence << :continue
      end
    ]

    run_concurrent_writers(callers)

    expect(2.times.map { results.pop }).to contain_exactly(true, true)
    action.reload
    expect(action).to be_failed
    expect(action.execution_status).to eq("completed_after_timeout")
    expect(action.execution_error).to start_with(ChatPendingAction::ConfirmationStalled.name)
    expect(action.transitions.where(event_type: "confirmation_completed_late")).to exist
    expect(action.start_confirmation!(status: "running", step: "Retrying...")).to be(false)
  end

  it "serializes cancellation with confirmation so only one transition wins" do
    action = pending_action
    results = Queue.new
    callers = [
      lambda do |barrier|
        barrier.wait(:decision_race)
        results << ChatPendingAction.find(action.id).start_confirmation!(status: "queued", step: "Waiting...")
      end,
      lambda do |barrier|
        barrier.wait(:decision_race)
        results << ChatPendingAction.find(action.id).cancel!
      end
    ]

    run_concurrent_writers(callers)

    expect(2.times.map { results.pop }).to contain_exactly(true, false)
    expect(action.reload.state).to be_in(%w[confirming cancelled])
  end
end
