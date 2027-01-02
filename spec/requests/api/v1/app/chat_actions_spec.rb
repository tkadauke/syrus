require "rails_helper"

RSpec.describe "Chat actions", type: :request do
  let(:user) { Factories.user(claude_oauth_token: "oat-test") }
  let(:repo) { Factories.repository(user: user) }
  let(:kind) { "direct" }
  let(:chat) { ChatSession.create!(user:, repository: repo, title: "Planning", conversation_kind: kind) }

  before { sign_in_as(user) }

  def revision
    Actions::Providers::Chat.revision(chat.reload)
  end

  def run_action(key, **values)
    post "/api/v1/app/chats/#{chat.id}/actions/#{key}", params: { account: user.id, revision: }.merge(values), as: :json
  end

  def discover(actor = user)
    post "/api/v1/app/actions/discover", params: { account: actor.id, provider: "core.chat", selection: [],
      route: "/chats/#{chat.id}", current: { type: "chat", id: chat.id.to_s, revision: } }, as: :json
    expect(response.parsed_body).to include("failed" => false)
    response.parsed_body.fetch("rows").pluck("key")
  end

  it "discovers the current chat, consumes a rename once and refuses stale and cross-account changes" do
    expect(discover).to include("rename", "pin", "start_loop", "new_in_repository")
    old = revision
    run_action("rename", name: "New title")
    expect(response).to be_successful
    expect(chat.reload.title).to eq("New title")
    run_action("rename", name: "Stale", revision: old)
    expect(response).to have_http_status(:conflict)
    run_action("pin", account: -1)
    expect(response).to have_http_status(:conflict)
    expect(chat.reload).not_to be_pinned
    run_action("pin")
    expect(chat.reload).to be_pinned
    expect(discover).to include("unpin")
    run_action("unpin")
    expect(chat.reload).not_to be_pinned
  end

  it "withholds owner controls from read-only viewers and refuses forged writes" do
    guest = Factories.user
    chat.chat_shares.create!(target: guest, shared_by_user: user)
    sign_in_as(guest)
    expect(discover(guest) & %w[pin destroy schedule share]).to be_empty
    run_action("destroy", account: guest.id)
    expect(response).not_to be_successful
    expect(chat.reload.deleted_at).to be_nil
  end

  it "archives the reviewed conversation as its owner" do
    expect(discover).to include("destroy")
    run_action("destroy")
    expect(response).to be_successful
    expect(chat.reload.deleted_at).to be_present
    expect(chat.deleted_by_user_id).to eq(user.id)
  end

  it "omits archived repositories from branch choices while retaining unattached conversations" do
    chat
    other = ChatSession.create!(user:, title: "Planning notes")
    repo.update!(archived_at: Time.current)
    post "/api/v1/app/actions/lookup", params: { account: user.id, provider: "core.chat", selection: [],
      route: "/", command: "branch", query: "Planning" }, as: :json
    expect(response.parsed_body.fetch("rows").pluck("id")).to contain_exactly(other.id.to_s)
  end

  it "creates one human wakeup and cancels only a pending wakeup in this chat" do
    old = revision
    values = { prompt: "Review", fire_at: 1.hour.from_now.iso8601 }
    run_action("schedule", **values)
    expect(response).to be_successful
    run_action("schedule", **values, revision: old)
    expect(response).to have_http_status(:conflict)
    wakeup = chat.wakeups.sole
    expect(wakeup).to have_attributes(prompt: "Review", chain_depth: 1, user:)
    delivery = chat.wakeups.create!(user:, fire_at: 1.minute.from_now, prompt: "Event", metadata: { source: "scoped_event" })
    run_action("options")
    expect(response.parsed_body.fetch("cancel_wakeup").map(&:first)).to eq([ wakeup.id ])
    run_action("cancel_wakeup", wakeup_id: wakeup.id)
    expect(wakeup.reload).to be_cancelled
    expect(discover).not_to include("cancel_wakeup")
    run_action("cancel_wakeup", wakeup_id: delivery.id)
    expect(delivery.reload).to be_pending
  end

  it "binds loop controls to the reviewed loop and its state" do
    run_action("start_loop", prompt: "Watch", interval_seconds: 120)
    expect(response).to be_successful
    original = chat.active_loop
    old = revision
    run_action("pause_loop")
    expect(original.reload).to be_paused
    expect(discover).to include("resume_loop", "stop_loop")
    run_action("resume_loop")
    expect(original.reload).to be_active
    run_action("stop_loop", revision: old)
    expect(response).to have_http_status(:conflict)
    run_action("stop_loop")
    expect(original.reload).to be_stopped
  end

  it "forks just the selected text and stages a Job for review" do
    chat.messages.create!(role: "assistant", content: { text: "Excluded" })
    item = chat.messages.create!(role: "assistant", content: { text: "Included" })
    run_action("fork", title: "Continuation", message_ids: [ item.id ])
    expect(response).to be_successful
    expect(user.chat_sessions.find_by!(title: "Continuation").messages.sole.extract_text_from_content).to eq("Included")
    run_action("proposal", title: "Fix", description: "Included", repository_id: repo.id)
    expect(response).to be_successful
    expect(chat.proposals.sole).to have_attributes(kind: "job", state: "proposed", body: "Included", repository: repo)
  end

  it "looks up accessible repositories and creates a chat once with the chosen repository" do
    repo
    post "/api/v1/app/actions/lookup", params: { account: user.id, provider: "core.chat", selection: [],
      route: "/", command: "new_in_repository", query: repo.slug }, as: :json
    target = response.parsed_body.fetch("rows").sole
    expect(target).to include("id" => repo.id.to_s, "label" => repo.slug)
    input = { account: user.id, repository_id: target["id"], revision: target["revision"], client_idempotency_key: SecureRandom.uuid }
    2.times do
      post "/api/v1/app/chat_actions/create", params: input, as: :json
      expect(response).to have_http_status(:created)
    end
    expect(user.chat_sessions.sole.repository).to eq(repo)
  end

  it "uses per-participant visibility, read state and explicit hidden targets" do
    chat.messages.create!(role: "assistant", content: { text: "Update" })
    expect(discover).to include("mark_read")
    run_action("mark_read")
    expect(discover).to include("mark_unread")
    run_action("mark_unread")
    run_action("hide")
    expect(discover).to include("unhide", "mark_read")
    post "/api/v1/app/actions/lookup", params: { account: user.id, provider: "core.chat", selection: [],
      route: "/", command: "unhide", query: "Planning" }, as: :json
    expect(response.parsed_body.fetch("rows")).to include(include("id" => chat.id.to_s, "revision" => revision))
    run_action("unhide")
    expect(discover).to include("hide")
  end

  it "allows attaching only an accessible repository and detaching just the chosen one" do
    other = Factories.repository(user:)
    denied = Factories.repository
    run_action("attach", repository_id: denied.id)
    expect(response).not_to be_successful
    run_action("attach", repository_id: other.id)
    expect(chat.reload.attached_repositories).to contain_exactly(repo, other)
    run_action("detach", repository_id: other.id)
    expect(chat.reload.attached_repositories).to contain_exactly(repo)
    chat.messages.create!(role: "assistant", content: { text: "Started" })
    expect(discover & %w[attach detach]).to be_empty
    run_action("detach", repository_id: repo.id)
    expect(response).to have_http_status(:conflict)
    expect(chat.reload.repository).to eq(repo)
  end

  it "creates and revokes an individual read-only share without adding a participant" do
    guest = Factories.user
    run_action("share", user_id: guest.id)
    expect(response).to be_successful
    share = chat.chat_shares.sole
    expect(share.target).to eq(guest)
    expect(chat.participants).not_to include(guest)
    run_action("revoke", id: share.id)
    expect(chat.chat_shares.reload).to be_empty
  end

  context "in a group chat" do
    let(:kind) { "group" }

    it "adds and removes participants while retaining the owner" do
      guest = Factories.user
      run_action("participants", user_id: guest.id)
      expect(chat.participants.reload).to include(guest)
      run_action("remove", user_id: user.id)
      expect(response).to have_http_status(:forbidden)
      run_action("remove", user_id: guest.id)
      expect(chat.participants.reload).to contain_exactly(user)
    end
  end

  it "edits and stops the reviewed goal and blocks changes during generation" do
    goal = ChatGoal.start!(chat_session: chat, prompt: "First")
    run_action("edit_goal", prompt: "Updated")
    expect(goal.reload.prompt).to eq("Updated")
    chat.update!(turn_in_flight: true)
    run_action("stop_goal")
    expect(response).to have_http_status(:conflict)
    chat.update!(turn_in_flight: false)
    run_action("stop_goal")
    expect(goal.reload).to be_cancelled
  end

  it "branches into a named conversation and clears only the source" do
    chat.messages.create!(role: "assistant", content: { text: "Original" })
    run_action("branch", title: "Copy")
    expect(response).to have_http_status(:created)
    run_action("clear_messages")
    expect(chat.active_messages).to be_empty
    expect(user.chat_sessions.find_by!(title: "Copy").active_messages.sole.extract_text_from_content).to eq("Original")
    run_action("destroy")
    expect(chat.reload).to be_deleted
  end

  it "sends a focused summary request through normal chat turn delivery" do
    chat.messages.create!(role: "assistant", content: { text: "Previous discussion" })
    run_action("summarize", prompt: "Next steps")
    expect(response).to be_successful
    expect(chat.messages.where(role: "user").sole.extract_text_from_content).to eq(I18n.t("api.chats.actions.summary", focus: "Next steps"))
  end

  it "rejects invalid schedules and withholds automation from bridge conversations" do
    run_action("schedule", prompt: "Later", fire_at: 2.years.from_now.iso8601)
    expect(response).to have_http_status(:unprocessable_content)
    expect(chat.wakeups).to be_empty
    chat.update!(origin_platform: ChatSession::MCP_BRIDGE_PLATFORM)
    expect(discover & %w[schedule start_loop summarize]).to be_empty
  end

  it "uses the normal repository default for the global new chat command" do
    chat
    post "/api/v1/app/chat_actions/create", params: { account: user.id, client_idempotency_key: SecureRandom.uuid }, as: :json
    expect(response).to have_http_status(:created)
    expect(user.chat_sessions.find(response.parsed_body.dig("chat", "id")).repository).to eq(repo)
  end

  it "only switches to a configured provider while idle" do
    user.update!(codex_api_key: "sk-test")
    chat.update!(chat_provider: "claude")
    expect { run_action("switch_provider", provider: "codex") }.to have_enqueued_job(SwitchChatProviderJob).with(chat.id, "codex")
    chat.update!(turn_in_flight: true)
    run_action("switch_provider", provider: "codex")
    expect(response).to have_http_status(:conflict)
  end

  it "stops the generation and rejects an idle retry" do
    chat.messages.create!(role: "user", sender_user: user, content: { text: "Check" })
    expect(discover).to include("stop")
    run_action("stop")
    expect(chat.reload).not_to be_turn_in_flight
    run_action("retry_turn")
    expect(response).to have_http_status(:conflict)
  end

  it "retries the scheduled turn without duplicating the user message" do
    item = chat.messages.create!(role: "user", sender_user: user, content: { text: "Retry" })
    chat.begin_turn_for!(item)
    retry_record = ChatTurnAutoRetryAttempt.create!(chat_session: chat, root_user_message: item, user_message: item,
      attempt_number: 1, scheduled_at: 5.minutes.from_now)
    expect(discover).to include("retry_turn")
    expect { run_action("retry_turn") }.to have_enqueued_job(ChatTurnJob).with(chat.id, item.id)
    expect(retry_record.reload.performed_at).to be_present
    expect(chat.messages.where(role: "user").sole).to eq(item)
  end

  context "in Coding Mode" do
    before do
      Feature.find_or_create_by!(slug: "coding_mode") { |item| item.assign_attributes(category: "Labs", name: "Coding Mode") }.update!(enabled: true)
      chat.update!(mode: "coding", coding_checkout_branch: "topic")
    end

    it "keeps submission behind the operator confirmation and removes it on feature disablement" do
      expect(discover).to include("submit", "cancel_coding_checkout")
      run_action("submit", repository_id: repo.id, branch: "other", title: "Title", description: "Changes")
      expect(response).to have_http_status(:conflict)
      expect(chat.pending_actions).to be_empty
      run_action("submit", repository_id: repo.id, branch: "topic", title: "Title", description: "Changes")
      expect(chat.pending_actions.reload.sole).to have_attributes(action: "submit_coding_changes", state: "pending", requested_by: "operator")
      Feature.find_by!(slug: "coding_mode").update!(enabled: false)
      expect(discover & %w[submit cancel_coding_checkout]).to be_empty
    end

    it "cancels a standalone checkout only while attached" do
      run_action("cancel_coding_checkout")
      expect(chat.reload.coding_checkout_branch).to be_nil
      expect(discover).not_to include("cancel_coding_checkout")
    end

    it "batches branch choices and returns the same revisions as individual chats" do
      job = Factories.job_record(user:, repository: repo, state: "implemented", branch_name: "topic", pr_number: 10)
      job.update_columns(state: "coding", linked_chat_id: chat.id)
      chat.chat_loops.create!(user:, prompt: "Check", cadence: "immediate", status: "paused", expires_at: 1.day.from_now)
      chats = [ chat ] + 6.times.map do |i|
        ChatSession.create!(user:, repository: Factories.repository(user:), title: "Planning #{i}", mode: "coding")
      end
      expected = chats.to_h { |item| [ item.id.to_s, Actions::Providers::Chat.revision(item.reload) ] }
      measure = lambda do |limit|
        context = Actions::Dispatch::Context.new(user:, route: "/", current: nil, focus: nil, selection: [], limit:, deadline: Float::INFINITY)
        queries = 0
        rows = ActiveSupport::Notifications.subscribed(->(*) { queries += 1 }, "sql.active_record") do
          Actions::Providers::Chat.lookup("branch", "Planning", context)
        end
        [ queries, rows.to_h { |row| [ row[:id], row[:revision] ] } ]
      end
      single, first = measure.call(1)
      expect(first.keys).to eq([ chats.last.id.to_s ])
      batch, choices = measure.call(chats.size)
      expect(choices).to eq(expected)
      expect(batch).to be <= single + 1
    end

    it "keeps a staged handoff and checkout intact when a stack detach is requested" do
      job = Factories.job_record(user:, repository: repo, state: "implemented", branch_name: "topic", pr_number: 10)
      job.update_columns(state: "coding", linked_chat_id: chat.id)
      expect(discover).to include("create_coding_handoff", "cancel_coding_checkout")
      run_action("create_coding_handoff", job_id: job.id)
      expect(chat.pending_actions.sole).to have_attributes(action: "complete_implement_step", state: "pending")
      run_action("detach_job")
      expect(response).to have_http_status(:not_found)
      expect(discover).not_to include("detach_job")
      expect(job.reload.linked_chat_id).to eq(chat.id)
      expect(chat.reload.coding_checkout_branch).to eq("topic")
      expect(chat.pending_actions.sole).to be_pending

      run_action("cancel_coding_checkout")
      expect(job.reload.linked_chat_id).to be_nil
      expect(chat.reload.coding_checkout_branch).to be_nil
    end
  end
end
