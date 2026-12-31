require "rails_helper"

RSpec.describe "API: /api/v1/app/chats/:id/goal", type: :request do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user(claude_oauth_token: "oat-test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:chat) { ChatSession.create!(user: user, repository: repository, mode: "planning") }

  def parse_body
    JSON.parse(response.body)
  end

  def expect_goal_prompt(message, action:)
    event = chat.scoped_events.find(message.content.fetch("chat_scoped_event_id"))
    expect(event.payload.dig("work_state", "action")).to eq(action)
    expect(event.payload.dig("goal", "id")).to eq(message.content.fetch("chat_goal_id"))
    expect(message.content.fetch("internal_prompt")).to include(event.payload.dig("goal", "prompt"))
    expect(message.content.fetch("text")).to be_present
    expect(message.content.fetch("text")).not_to include(event.payload.dig("goal", "prompt"))
  end

  def enable_coding_mode!(enabled: true)
    Feature.find_or_create_by!(slug: "coding_mode") { |feature| feature.category = "Labs"; feature.name = "Coding Mode" }.update!(enabled: enabled)
  end

  before { sign_in_as(user) }

  it "creates and reads an active goal" do
    clear_enqueued_jobs

    put "/api/v1/app/chats/#{chat.id}/goal", params: {
      goal: {
        prompt: "Plan the billing launch",
        completion_condition: "The launch plan is ready",
        approval_policy: "manual",
        auto_file_proposals: true
      }
    }

    expect(response).to have_http_status(:ok)
    active_goal = parse_body["active_goal"]
    expect(active_goal).to include(
      "prompt" => "Plan the billing launch",
      "completion_condition" => "The launch plan is ready",
      "status" => "active",
      "approval_policy" => "manual",
      "auto_file_proposals" => true,
      "auto_submit_jobs" => false
    )
    expect(active_goal["mode_snapshot"]).to include("mode" => "planning", "repository_id" => repository.id)
    message = chat.reload.messages.last
    expect(message).to have_attributes(role: "system")
    expect_goal_prompt(message, action: "start")
    expect(message.content).to include(
      "source" => "goal_continuation",
      "goal_continuation" => true,
      "chat_goal_id" => active_goal["id"]
    )
    expect(chat.scoped_events.last).to have_attributes(source_kind: "goal_started")
    expect(ChatTurnJob).to have_been_enqueued.with(chat.id, chat.messages.last.id)

    get "/api/v1/app/chats/#{chat.id}"

    transcript_message = parse_body.fetch("messages").last
    expect(transcript_message).to include(
      "role" => "system",
      "text" => "Goal continuation started."
    )
    expect(transcript_message.dig("content", "internal_prompt")).to eq(message.content.fetch("internal_prompt"))
    expect(transcript_message.dig("content", "internal_prompt")).to include("Begin work immediately under the newly active goal.")
    expect(transcript_message["text"]).not_to include("Event:")

    get "/api/v1/app/chats/#{chat.id}/goal"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("active_goal", "id")).to eq(active_goal["id"])
  end

  it "handles /goal as a backend system command instead of sending it to the agent" do
    clear_enqueued_jobs

    expect {
      post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "/goal plan the billing launch" } }
    }.to change(ChatGoal, :count).by(1)
      .and change(ChatMessage, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("active_goal", "prompt")).to eq("plan the billing launch")
    message = chat.reload.messages.last
    expect(message).to have_attributes(role: "system")
    expect_goal_prompt(message, action: "start")
    expect(message.content).to include(
      "source" => "goal_continuation",
      "chat_goal_id" => chat.active_goal.id
    )
    expect(chat.messages.last.content["text"]).not_to eq("/goal plan the billing launch")
    expect(ChatTurnJob).to have_been_enqueued.with(chat.id, chat.messages.last.id)
  end

  it "records a goal wake event when a goal-linked proposal is confirmed" do
    clear_enqueued_jobs
    goal = chat.chat_goals.create!(prompt: "Plan billing")
    proposal = chat.proposals.create!(
      repository: repository,
      chat_goal: goal,
      slug: "billing-job",
      title: "Billing job",
      body: "Do the billing work.",
      kind: "job"
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm"
    }.to change(ChatScopedEvent.where(chat_session: chat), :count).by(1)

    expect(response).to have_http_status(:ok)
    event = chat.scoped_events.last
    expect(event).to have_attributes(source_kind: "goal_proposal_confirmed", proposal_id: proposal.id)
    expect(chat.reload).to be_turn_in_flight
    expect(chat.chat_queued_messages.pending.last.content).to include("source" => "goal_continuation")
  end

  it "records a goal wake event when a goal-linked Epic bundle is confirmed" do
    clear_enqueued_jobs
    goal = chat.chat_goals.create!(prompt: "Plan billing")
    proposal = chat.proposals.create!(
      repository: repository,
      chat_goal: goal,
      slug: "billing-epic",
      title: "Billing epic",
      body: "Coordinate the billing work.",
      kind: "epic"
    )
    proposal.child_proposals.create!(
      chat_session: chat,
      repository: repository,
      chat_goal: goal,
      slug: "billing-job",
      title: "Billing job",
      body: "Do the billing work.",
      kind: "job"
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm"
    }.to change(ChatScopedEvent.where(chat_session: chat), :count).by(1)

    expect(response).to have_http_status(:ok)
    event = chat.scoped_events.last
    expect(event).to have_attributes(source_kind: "goal_proposal_confirmed", proposal_id: proposal.id)
    expect(event.payload.dig("work_state", "materialized")).to include(
      a_string_matching(/\AJOB-\d+:/),
      a_string_matching(/\AEPIC-\d+:/)
    )
    expect(chat.chat_queued_messages.pending.last.content).to include("source" => "goal_continuation")
  end

  it "updates an existing active goal instead of creating a second one" do
    chat.chat_goals.create!(
      prompt: "Old prompt",
      completion_condition: "Original condition",
      approval_policy: "manual",
      auto_file_proposals: true
    )
    clear_enqueued_jobs

    expect {
      patch "/api/v1/app/chats/#{chat.id}/goal", params: { goal: { prompt: "New prompt" } }
    }.not_to change(ChatMessage, :count)

    expect(response).to have_http_status(:ok)
    expect(chat.chat_goals.count).to eq(1)
    expect(parse_body["active_goal"]).to include(
      "prompt" => "New prompt",
      "completion_condition" => "Original condition",
      "approval_policy" => "manual",
      "auto_file_proposals" => true
    )
    expect(ChatTurnJob).not_to have_been_enqueued
    expect(ChatScopedEvent.where(chat_session: chat, source_kind: "goal_started")).to be_empty
  end

  it "wakes the chat when upsert resumes a paused goal" do
    goal = chat.chat_goals.create!(prompt: "Old prompt")
    goal.pause!
    clear_enqueued_jobs

    expect {
      patch "/api/v1/app/chats/#{chat.id}/goal", params: { goal: { prompt: "New prompt" } }
    }.to change(ChatMessage, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(goal.reload).to be_active
    message = chat.messages.last
    expect(message).to have_attributes(role: "system")
    expect_goal_prompt(message, action: "start")
    expect(message.content).to include(
      "source" => "goal_continuation",
      "chat_goal_id" => goal.id
    )
    expect(ChatScopedEvent.where(chat_session: chat, source_kind: "goal_started").count).to eq(1)
    expect(ChatTurnJob).to have_been_enqueued.with(chat.id, chat.messages.last.id)
  end

  it "allows partial updates without requiring prompt" do
    chat.chat_goals.create!(prompt: "Old prompt")

    patch "/api/v1/app/chats/#{chat.id}/goal", params: { goal: { completion_condition: "Stop when done." } }

    expect(response).to have_http_status(:ok)
    expect(parse_body["active_goal"]).to include(
      "prompt" => "Old prompt",
      "completion_condition" => "Stop when done."
    )
  end

  it "uses the requested repository in the persisted goal and mode snapshot" do
    other_repository = Factories.repository(user: user, owner: "acme", name: "api")

    put "/api/v1/app/chats/#{chat.id}/goal", params: { goal: { prompt: "Plan API work", repository_id: other_repository.id } }

    expect(response).to have_http_status(:ok)
    expect(parse_body["active_goal"]).to include("repository_id" => other_repository.id)
    expect(parse_body.dig("active_goal", "mode_snapshot", "repository_id")).to eq(other_repository.id)
  end

  it "pauses, resumes, stops, and returns the stopped goal payload" do
    goal = chat.chat_goals.create!(prompt: "Keep going")

    post "/api/v1/app/chats/#{chat.id}/goal/pause"
    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("active_goal", "status")).to eq("paused")

    clear_enqueued_jobs
    expect {
      post "/api/v1/app/chats/#{chat.id}/goal/resume"
    }.to change(ChatMessage, :count).by(1)
    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("active_goal", "status")).to eq("active")
    message = chat.messages.last
    expect(message).to have_attributes(role: "system")
    expect(message.content).to include("source" => "goal_continuation")
    expect(message.content["text"]).to eq("Goal resumed. Continuing...")
    expect_goal_prompt(message, action: "resume")
    expect(ChatTurnJob).to have_been_enqueued.with(chat.id, chat.messages.last.id)

    post "/api/v1/app/chats/#{chat.id}/goal/stop", params: { reason: "operator_stopped" }
    expect(response).to have_http_status(:ok)
    expect(parse_body["active_goal"]).to include("status" => "cancelled", "terminal_reason" => "operator_stopped")
    expect(goal.reload).to have_attributes(status: "cancelled", terminal_reason: "operator_stopped")
  end

  it "completes and blocks active goals with terminal reasons" do
    complete_goal = chat.chat_goals.create!(prompt: "Finish it")
    post "/api/v1/app/chats/#{chat.id}/goal/complete", params: { reason: "success" }

    expect(response).to have_http_status(:ok)
    expect(complete_goal.reload).to have_attributes(status: "completed", terminal_reason: "success")

    blocked_goal = chat.chat_goals.create!(prompt: "Try again")
    post "/api/v1/app/chats/#{chat.id}/goal/block", params: { reason: "needs_credentials", details: { "provider" => "github" } }

    expect(response).to have_http_status(:ok)
    expect(blocked_goal.reload).to have_attributes(status: "blocked", terminal_reason: "needs_credentials")
    expect(blocked_goal.terminal_details).to eq("provider" => "github")
  end

  it "rejects auto policies that do not match the chat mode" do
    put "/api/v1/app/chats/#{chat.id}/goal", params: { goal: { prompt: "Plan", auto_submit_jobs: true } }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
  end

  it "respects coding mode feature gates when starting a coding goal" do
    chat.update!(mode: "coding")
    enable_coding_mode!(enabled: false)

    put "/api/v1/app/chats/#{chat.id}/goal", params: { goal: { prompt: "Implement it", auto_submit_jobs: true } }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("feature_disabled")
  end

  it "allows coding goals to auto-submit jobs when coding mode is enabled" do
    chat.update!(mode: "coding")
    enable_coding_mode!

    put "/api/v1/app/chats/#{chat.id}/goal", params: { goal: { prompt: "Implement it", auto_submit_jobs: true } }

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("active_goal", "auto_submit_jobs")).to eq(true)
  end

  it "returns active goal JSON in show and index payloads" do
    goal = chat.chat_goals.create!(prompt: "Make progress", auto_file_proposals: true)

    get "/api/v1/app/chats/#{chat.id}"
    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("chat", "active_goal", "id")).to eq(goal.id)
    expect(parse_body.dig("active_goal", "id")).to eq(goal.id)

    get "/api/v1/app/chats"
    expect(response).to have_http_status(:ok)
    serialized = parse_body.fetch("groups").flat_map { |group| group.fetch("chats") }.find { |row| row["id"] == chat.id }
    expect(serialized.dig("active_goal", "id")).to eq(goal.id)
  end

  it "returns the latest terminal goal when no goal is active" do
    goal = chat.chat_goals.create!(prompt: "Make progress")
    goal.block!(reason: "needs_credentials")
    older_goal = chat.chat_goals.create!(prompt: "Older terminal goal", created_at: 1.hour.ago, updated_at: 1.hour.ago)
    older_goal.cancel!(reason: "superseded")

    get "/api/v1/app/chats/#{chat.id}/goal"
    expect(response).to have_http_status(:ok)
    expect(parse_body["active_goal"]).to include(
      "id" => goal.id,
      "status" => "blocked",
      "terminal_reason" => "needs_credentials"
    )

    get "/api/v1/app/chats"
    expect(response).to have_http_status(:ok)
    serialized = parse_body.fetch("groups").flat_map { |group| group.fetch("chats") }.find { |row| row["id"] == chat.id }
    expect(serialized["active_goal"]).to include("id" => goal.id, "status" => "blocked")
  end

  it "prefers an active goal over a newer terminal goal in the index payload" do
    terminal_goal = chat.chat_goals.create!(prompt: "Newer terminal goal", created_at: Time.current, updated_at: Time.current)
    terminal_goal.complete!(reason: "done")
    active_goal = chat.chat_goals.create!(prompt: "Keep going", created_at: 1.hour.ago, updated_at: 1.hour.ago)

    get "/api/v1/app/chats"
    expect(response).to have_http_status(:ok)

    serialized = parse_body.fetch("groups").flat_map { |group| group.fetch("chats") }.find { |row| row["id"] == chat.id }
    expect(serialized["active_goal"]).to include("id" => active_goal.id, "status" => "active")
  end

  it "does not expose another user's chat goal" do
    other = Factories.user
    other_chat = ChatSession.create!(user: other, repository: Factories.repository(user: other))

    get "/api/v1/app/chats/#{other_chat.id}/goal"

    expect(response).to have_http_status(:not_found)
  end
end
