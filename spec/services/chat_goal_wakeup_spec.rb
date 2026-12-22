require "rails_helper"

RSpec.describe ChatGoalWakeup, type: :service do
  include ActiveJob::TestHelper

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat) { ChatSession.create!(user: user, repository: repository, chat_provider: "claude") }
  let(:goal) { chat.chat_goals.create!(prompt: "Ship the launch plan") }

  before { clear_enqueued_jobs }

  it "records a deduped scoped event and dispatches one continuation" do
    expect {
      2.times do
        described_class.publish_work_event!(
          goal: goal,
          kind: "job_implemented",
          subject: "Job implemented",
          summary: "JOB-1 implemented.",
          repository: repository,
          work_state: { "state" => "implemented" },
          dedupe_key: "goal:#{goal.id}:job:1:implemented"
        )
      end
    }.to change(ChatScopedEvent, :count).by(1)
      .and change(ChatMessage, :count).by(1)

    message = chat.messages.last
    expect(message.role).to eq("system")
    expect(message.content["text"]).to eq("Goal continuation started.")
    expect(message.content["internal_prompt"]).to include("Continue the active goal after this goal-linked work boundary.")
    expect(message.content["internal_prompt"]).to include('"kind": "goal_job_implemented"')
    expect(message.content).to include(
      "source" => "goal_continuation",
      "goal_continuation" => true,
      "chat_goal_id" => goal.id
    )
    expect(ChatTurnJob).to have_been_enqueued.with(chat.id, message.id)
  end

  it "uses a compact resume display text while preserving the internal continuation prompt" do
    goal.pause!
    goal.resume!

    described_class.publish_control!(goal, action: "resume")

    message = chat.messages.last
    expect(message).to have_attributes(role: "system")
    expect(message.content["text"]).to eq("Goal resumed. Continuing...")
    expect(message.content["internal_prompt"]).to include("Continue the active goal after this goal-linked work boundary.")
    expect(message.content["internal_prompt"]).to include('"action": "resume"')
    expect(ChatTurnJob).to have_been_enqueued.with(chat.id, message.id)
  end

  it "does not enqueue continuation turns for paused or stopped goals" do
    goal.pause!

    described_class.publish_work_event!(
      goal: goal,
      kind: "job_implemented",
      subject: "Job implemented",
      summary: "JOB-1 implemented.",
      repository: repository,
      work_state: { "state" => "implemented" },
      dedupe_key: "goal:#{goal.id}:paused"
    )

    expect(chat.messages).to be_empty
    expect(ChatScopedEvent.where(chat_session: chat)).to be_empty

    goal.resume!
    goal.stop!
    described_class.publish_work_event!(
      goal: goal,
      kind: "job_approved",
      subject: "Job approved",
      summary: "JOB-1 approved.",
      repository: repository,
      work_state: { "state" => "approved" },
      dedupe_key: "goal:#{goal.id}:stopped"
    )

    expect(chat.messages).to be_empty
  end

  it "queues but does not dispatch while a chat turn is active" do
    chat.update!(turn_in_flight: true)

    described_class.publish_work_event!(
      goal: goal,
      kind: "job_implemented",
      subject: "Job implemented",
      summary: "JOB-1 implemented.",
      repository: repository,
      work_state: { "state" => "implemented" },
      dedupe_key: "goal:#{goal.id}:busy"
    )

    expect(chat.chat_queued_messages.pending.count).to eq(1)
    expect(chat.messages).to be_empty
    expect(ChatTurnJob).not_to have_been_enqueued
  end

  describe "blocked boundaries" do
    def publish(kind:, summary:, work_state:)
      described_class.publish_work_event!(
        goal: goal, kind: kind, subject: "Subject", summary: summary, repository: repository,
        work_state: work_state, dedupe_key: "goal:#{goal.id}:#{SecureRandom.hex(4)}"
      )
      goal.reload.consecutive_blocked_events
    end

    it "does not treat blocked/failed/cancelled wording in the summary as a blocked boundary" do
      count = publish(kind: "job_implemented", summary: "blocked failed cancelled archived",
                      work_state: { "state" => "implemented" })

      expect(count).to eq(0)
    end

    it "treats a gave_up or cancelled closure reason as blocked" do
      expect(publish(kind: "job_closed", summary: "closed",
                     work_state: { "state" => "closed", "closure_reason" => "too_many_failures" })).to eq(1)
      expect(publish(kind: "job_closed", summary: "closed",
                     work_state: { "state" => "closed", "closure_reason" => "operator_cancelled" })).to eq(1) # new signature restarts the count
    end

    it "does not treat a delivered closure reason as blocked" do
      expect(publish(kind: "job_closed", summary: "closed with pr_merged",
                     work_state: { "state" => "closed", "closure_reason" => "pr_merged" })).to eq(0)
    end

    it "treats an epic_blocked event as blocked" do
      expect(publish(kind: "epic_blocked", summary: "x", work_state: { "state" => "archived" })).to eq(1)
    end
  end

  it "preserves the no-op iteration counter across non-blocked wakeups" do
    goal.update!(
      consecutive_no_op_iterations: 2,
      last_iteration_signature: "goal:#{goal.id}:empty",
      consecutive_blocked_events: 2,
      last_blocked_signature: "goal_job_failed:failed"
    )

    described_class.publish_work_event!(
      goal: goal,
      kind: "job_implemented",
      subject: "Job implemented",
      summary: "Goal-linked work was implemented.",
      repository: repository,
      work_state: { "state" => "implemented" },
      dedupe_key: "goal:#{goal.id}:preserve-no-op-count"
    )

    expect(goal.reload).to have_attributes(
      consecutive_no_op_iterations: 2,
      last_iteration_signature: "goal:#{goal.id}:empty",
      consecutive_blocked_events: 0,
      last_blocked_signature: nil
    )
  end

  it "publishes wakeups when a goal-linked Job reaches implementation, approval, and close milestones" do
    job = Factories.job_record(user: user, repository: repository, state: "queued", chat_goal: goal, issue_number: 12)

    expect {
      job.update!(state: "implemented")
      expect(job).to be_implemented
      job.send(:publish_goal_implemented_event)
      job.update!(state: "approved")
      expect(job).to be_approved
      job.send(:publish_goal_approved_event)
      job.update!(state: "closed", closure_reason: "pr_merged")
      expect(job).to be_closed
      job.send(:publish_goal_closed_event)
    }.to change(ChatScopedEvent.where(chat_session: chat), :count).by(3)

    events = chat.scoped_events.order(:id).last(3)
    expect(events.map(&:source_kind)).to eq(%w[goal_job_implemented goal_job_approved goal_job_closed])
    expect(events.map { |event| event.payload.dig("work_state", "state") }).to eq(%w[implemented approved closed])
    expect(events.map { |event| event.payload["summary"] }).to eq([
      "#{job.slug} reached implemented.",
      "#{job.slug} was approved.",
      "#{job.slug} closed with pr_merged."
    ])
  end

  it "publishes wakeups when a goal-linked Epic completes" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress", chat_goal: goal)

    expect {
      epic.update!(state: "done", done_at: Time.current)
    }.to change(ChatScopedEvent.where(chat_session: chat), :count).by(1)

    expect(chat.scoped_events.last.source_kind).to eq("goal_epic_completed")
  end
end
