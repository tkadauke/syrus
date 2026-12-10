require "rails_helper"

RSpec.describe ChatGoalIterationAuditor, type: :service do
  include ActiveJob::TestHelper

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat) { ChatSession.create!(user: user, repository: repository) }

  before { clear_enqueued_jobs }

  it "queues the next iteration after a productive conversational turn without linked work" do
    goal = ChatGoal.create!(
      chat_session: chat,
      user: user,
      repository: repository,
      prompt: "Perform a long QA review",
      mode_snapshot: { "mode" => "planning", "repository_id" => repository.id }
    )
    message = chat.messages.create!(
      role: "system",
      content: {
        "text" => "Goal continuation started.",
        "source" => "goal_continuation",
        "goal_continuation" => true,
        "chat_goal_id" => goal.id,
        "iteration" => 1
      }
    )
    chat.messages.create!(
      role: "assistant",
      content: [ { "type" => "text", "text" => "I completed the first QA area; more remain." } ]
    )

    described_class.after_turn!(chat_session: chat, user_message: message)

    expect(goal.reload).to have_attributes(status: "active", consecutive_no_op_iterations: 0, iteration_count: 1)
    continuation = chat.messages.order(:id).last
    expect(continuation.content).to include(
      "source" => "goal_continuation",
      "goal_continuation" => true,
      "chat_goal_id" => goal.id,
      "iteration" => 1
    )
    expect(continuation.content["internal_prompt"]).to include("previous productive turn ended normally")
    expect(ChatTurnJob).to have_been_enqueued.with(chat.id, continuation.id).once

    event = chat.scoped_events.find_by!(source_kind: "goal_turn_finished")
    expect(event.payload["work_state"]).to include(
      "decision" => "continue",
      "termination_category" => "completed",
      "consecutive_no_op_iterations" => 0
    )
  end

  it "deduplicates repeated finalization callbacks for the same turn" do
    goal = ChatGoal.create!(chat_session: chat, user: user, repository: repository, prompt: "Keep going")
    message = chat.messages.create!(
      role: "system",
      content: { "goal_continuation" => true, "chat_goal_id" => goal.id, "text" => "Continue" }
    )
    chat.messages.create!(role: "assistant", content: { "text" => "Progress." })

    2.times { described_class.after_turn!(chat_session: chat, user_message: message) }

    expect(chat.scoped_events.where(source_kind: "goal_turn_finished").count).to eq(1)
    expect(chat.chat_queued_messages.count + chat.messages.where("json_extract(content, '$.source') = ?", "goal_continuation").count).to be <= 2
    expect(ChatTurnJob).to have_been_enqueued.once
  end

  it "records but does not continue provider errors or confirmation boundaries" do
    %w[provider_error confirmation_required].each do |category|
      goal = ChatGoal.create!(chat_session: chat, user: user, repository: repository, prompt: "Keep going")
      message = chat.messages.create!(
        role: "system",
        content: { "goal_continuation" => true, "chat_goal_id" => goal.id, "text" => "Continue" }
      )

      described_class.after_turn!(chat_session: chat, user_message: message, termination_category: category)

      event = chat.scoped_events.order(:id).last
      expect(event.payload["work_state"]).to include("decision" => "stop", "termination_category" => category)
      expect(goal.reload).to be_active
      goal.stop!
    end

    expect(ChatTurnJob).not_to have_been_enqueued
  end

  it "audits goal continuations nested inside a batched internal notice message" do
    goal = ChatGoal.create!(
      chat_session: chat,
      user: user,
      repository: repository,
      prompt: "Keep implementing",
      mode_snapshot: { "mode" => "coding", "repository_id" => repository.id }
    )
    message = chat.messages.create!(
      role: "system",
      content: {
        "text" => "Goal continuation started.\n\nProposal confirmed. JOB-716 was created.",
        "source" => "queued_internal_notice_batch",
        "notices" => [
          {
            "queued_message_id" => 1,
            "text" => "Goal continuation started.",
            "source" => "goal_continuation",
            "content" => {
              "text" => "Goal continuation started.",
              "internal_prompt" => "Continue with private goal context.",
              "source" => "goal_continuation",
              "goal_continuation" => true,
              "chat_goal_id" => goal.id,
              "iteration" => 1
            }
          },
          {
            "queued_message_id" => 2,
            "text" => "Proposal confirmed. JOB-716 was created.",
            "source" => "proposal_notification",
            "content" => {
              "text" => "Proposal confirmed. JOB-716 was created.",
              "source" => "proposal_notification",
              "outcome" => "confirmed",
              "acknowledgment" => "Confirmed JOB-716."
            }
          }
        ]
      }
    )

    described_class.after_turn!(chat_session: chat, user_message: message)

    expect(goal.reload.consecutive_no_op_iterations).to eq(1)
    expect(goal.last_iteration_signature).to eq("goal:#{goal.id}:empty")
  end

  it "blocks after three wakeups whose continuation turns create no goal work" do
    goal = ChatGoal.create!(
      chat_session: chat,
      user: user,
      repository: repository,
      prompt: "Keep implementing",
      mode_snapshot: { "mode" => "coding", "repository_id" => repository.id }
    )
    job = Factories.job_record(
      user: user,
      repository: repository,
      chat_goal: goal,
      state: "queued",
      issue_number: 12
    )
    state_changes = [
      [ { state: "implemented" }, :publish_goal_implemented_event ],
      [ { state: "approved" }, :publish_goal_approved_event ],
      [ { state: "closed", closure_reason: "pr_merged" }, :publish_goal_closed_event ]
    ]
    signatures = []
    base_time = Time.current

    state_changes.each_with_index do |(attributes, publish_event), index|
      travel_to(base_time + index + 1) do
        job.update!(attributes)
        job.send(publish_event)
        message = chat.chat_queued_messages.order(:id).last

        described_class.after_turn!(chat_session: chat, user_message: message)
        signatures << goal.reload.last_iteration_signature
        chat.update!(turn_in_flight: false)
      end
    end

    expect(signatures.uniq.size).to eq(ChatGoal::MAX_CONSECUTIVE_NO_OP_ITERATIONS)
    expect(goal.reload).to have_attributes(
      status: "blocked",
      terminal_reason: "max_consecutive_no_op_iterations",
      consecutive_no_op_iterations: ChatGoal::MAX_CONSECUTIVE_NO_OP_ITERATIONS,
      last_iteration_signature: signatures.last
    )
    expect(chat.messages.order(:id).last.content["text"]).to eq(
      "Goal blocked after 3 continuation turns made no provenance-linked progress."
    )
  end

  it "resets consecutive no-op iterations when a continuation creates goal work" do
    goal = ChatGoal.create!(
      chat_session: chat,
      user: user,
      repository: repository,
      prompt: "Keep implementing",
      mode_snapshot: { "mode" => "coding", "repository_id" => repository.id }
    )
    goal.update!(
      consecutive_no_op_iterations: 2,
      last_iteration_signature: "goal:#{goal.id}:empty"
    )
    message = chat.messages.create!(
      role: "system",
      content: {
        "text" => "Goal continuation started.",
        "source" => "goal_continuation",
        "goal_continuation" => true,
        "chat_goal_id" => goal.id
      }
    )
    Factories.job_record(user: user, repository: repository, chat_goal: goal)

    described_class.after_turn!(chat_session: chat, user_message: message)

    expect(goal.reload.consecutive_no_op_iterations).to eq(0)
    expect(goal.last_iteration_signature).to be_present
  end
end
