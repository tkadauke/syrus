require "rails_helper"

RSpec.describe "Chat proposal Actions", type: :request do
  let(:user) { Factories.user(admin: true) }
  let(:repository) { Factories.repository(user:) }
  let(:chat) { ChatSession.create!(user:, repository:, title: "Design") }
  let(:path) { "/api/v1/app/chats/#{chat.id}" }
  let(:proposal) { chat.proposals.create!(title: "Test plan", slug: "plan", body: "Write tests", repository:) }
  let(:job) { Factories.job_record(repository:) }
  let(:pending) { chat.pending_actions.create!(action: "cancel_job", payload: { job_id: job.id }) }

  before { sign_in_as(user) }

  def current
    { type: "chat", id: chat.id.to_s, revision: chat.reload.entity_revision.to_s }
  end

  def read(command = nil, target: current, query: "")
    post "/api/v1/app/actions/#{command ? 'lookup' : 'discover'}", params: {
      provider: "core.chat_proposals", account: user.id, current: target, route: "/chats/#{chat.id}", selection: [], command:, query:
    }, as: :json
    expect(response).to be_successful
    expect(response.parsed_body["failed"]).to be(false)
    response.parsed_body.fetch("rows")
  end

  def review(command, target = current)
    post "#{path}/action_review", params: { command:, account: user.id, target: }, as: :json
    expect(response).to be_successful
    response.parsed_body.fetch("review")
  end

  def run_action(command, **args)
    post "#{path}/automation", params: { action_review: review(command), **args }, as: :json
    expect(response).to be_successful
  end

  it "limits discovery to the active owner and excludes retired and Local Mode tools" do
    proposal
    expect(read.pluck("key")).to include("edit_proposal", "confirm_proposal", "reject_proposal", "create_batch", "propose_job", "propose_bundle")
    expect(read.pluck("key")).not_to include("propose_epic", "coding_job")
    expect(read(target: current.merge(revision: "old"))).to be_empty
    other = ChatSession.create!(user: Factories.user)
    expect(read(target: current.merge(id: other.id.to_s, revision: other.entity_revision.to_s))).to be_empty
  end

  it "keeps drafts unfiled and creates a bundle with its own child Jobs" do
    draft = { title: "Document behaviour", body: "Explain it", os: "linux" }
    expect {
      run_action("propose_job", **draft, repository_id: repository.id)
      run_action("propose_bundle", **draft, repository_id: repository.id, jobs: [ draft, draft.merge(title: "Verify") ])
    }.not_to change(Job, :count)
    expect(chat.proposals.proposed.where.not(kind: "epic").pluck(:title)).to contain_exactly(draft[:title], draft[:title], "Verify")
    expect(chat.proposals.proposed.epic.sole.child_proposals).to all(be_proposed)
  end

  it "updates and removes this chat's pinned context only after review" do
    expect(read.find { |row| row["key"] == "remove_context" }["disabled"]).to be_present
    token = review("update_context")
    expect(chat.reload.pinned_context).to be_blank
    run_action("update_context", content: "Read the guide")
    expect(chat.reload.pinned_context).to eq("Read the guide")
    post "#{path}/automation", params: { action_review: token, content: "Overwrite" }, as: :json
    expect(response).to have_http_status(:conflict)
    run_action("remove_context")
    expect(chat.reload.pinned_context).to be_nil
  end

  it "rejects changed proposals and submits the fresh selection through the chat endpoint" do
    proposal
    token = review("reject_proposal", read("reject_proposal", query: "plan").sole)
    proposal.update!(body: "Revised")
    post "#{path}/proposals/#{proposal.id}/reject", params: { action_review: token }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(proposal.reload).to be_proposed
    token = review("reject_proposal", read("reject_proposal").sole)
    post "#{path}/proposals/#{proposal.id}/reject", params: { action_review: token }, as: :json
    expect(response).to be_successful
    expect(proposal.reload).to be_rejected
  end

  it "withdraws the chosen standalone action without confirming its effect" do
    pending
    expect(read.pluck("key")).to include("confirm_pending", "delete_pending", "withdraw")
    token = review("withdraw", read("withdraw").sole)
    post "#{path}/automation", params: { action_review: token }, as: :json
    expect(response).to be_successful
    expect(pending.reload).to be_rejected
  end

  it "reviews group members together and invalidates the review when one changes" do
    group = PendingActionGroup.create_with_members!(chat_session: chat, member_attributes: [ { action: "cancel_job", payload: { job_id: job.id } } ])
    expect(read.pluck("key")).to include("confirm_group", "reject_group")
    expect(read.pluck("key")).not_to include("delete_group", "withdraw", "confirm_pending")
    token = review("reject_group", read("reject_group").sole)
    group.chat_pending_actions.first.update!(reason: "Changed")
    post "#{path}/pending_action_groups/#{group.id}/reject", params: { action_review: token }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(group.reload).to be_pending
    token = review("reject_group", read("reject_group").sole)
    post "#{path}/pending_action_groups/#{group.id}/reject", params: { action_review: token }, as: :json
    expect(group.reload).to be_rejected
  end

  it "queues only the reviewed selection and rejects substituted cards" do
    proposal
    token = review("create_batch")
    body = { action_review: token, proposal_ids: [ proposal.id ], request_key: "batch", route_to_backlog: true }
    post "#{path}/proposal_batches", params: body.merge(proposal_ids: [ proposal.id + 1 ]), as: :json
    expect(response).to have_http_status(:conflict)
    post "#{path}/proposal_batches", params: body, as: :json
    expect(response).to have_http_status(:accepted)
    expect(chat.proposal_batches.sole.proposal_ids).to eq([ proposal.id ])
  end

  it "retains the permission request when Local Mode needs operator approval" do
    allow(Feature).to receive(:local_mode_enabled?).and_return(true)
    chat.update!(mode: "local")
    run_action("coding_job", title: "Local fix", body: "Fix locally", repository_id: repository.id)
    expect(response.parsed_body).to include("completed" => false, "awaiting_approval" => true)
    expect(chat.pending_actions.sole).to be_authorization_request
    expect(Job.where(linked_chat_id: chat.id)).to be_empty
  end

  it "creates a linked coding Job only in enabled Local Mode" do
    management = Permissions::Management.new(user)
    operation = McpToolRegistry.entry_for(Mcp::Tools::CreateCodingJobTool).descriptor.operation
    plan = management.profile_plan(profile_key: "full_access@v1", subject_selector_type: "local_chat")
    plan[:replacements].select! { |replacement| replacement[:descriptor].operation == operation }
    management.apply_profile!(plan:, actor: user)
    allow(Feature).to receive(:local_mode_enabled?).and_return(true)
    chat.update!(mode: "local")
    expect(read.pluck("key")).to include("coding_job")
    run_action("coding_job", title: "Local fix", body: "Fix locally", repository_id: repository.id)
    expect(Job.find_by!(linked_chat_id: chat.id)).to be_coding
    expect(read.find { |row| row["key"] == "coding_job" }["disabled"]).to be_present
  end

  it "edits a draft in place before a separate confirmation files it" do
    proposal
    edit = review("edit_proposal", read("edit_proposal").sole)
    patch "#{path}/proposals/#{proposal.id}", params: { action_review: edit, proposal: { title: "Reviewed plan", body: "Review first." } }, as: :json
    expect(response).to be_successful
    expect(proposal.reload).to have_attributes(title: "Reviewed plan", state: "proposed", job: nil)
    confirm = review("confirm_proposal", read("confirm_proposal").sole)
    post "#{path}/proposals/#{proposal.id}/confirm", params: { action_review: confirm, route_to_backlog: true }, as: :json
    expect(response).to be_successful
    expect(proposal.reload).to be_confirmed
    expect(proposal.job.issue_title).to eq("Reviewed plan")
  end

  it "does not redirect a reviewed pending action to another card or another operation" do
    pending
    other = chat.pending_actions.create!(action: "cancel_job", payload: { job_id: Factories.job_record(repository:, issue_number: 42).id })
    token = review("delete_pending", read("delete_pending").find { |row| row["id"] == pending.id.to_s })
    delete "#{path}/pending_actions/#{other.id}", params: { action_review: token, proposal_id: pending.id.to_s }, as: :json
    expect(response).to have_http_status(:conflict)
    post "#{path}/pending_actions/#{pending.id}/confirm", params: { action_review: token }, as: :json
    expect(response).to have_http_status(:conflict)
    delete "#{path}/pending_actions/#{pending.id}", params: { action_review: token }, as: :json
    expect(pending.reload).to be_rejected
    expect(other.reload).to be_pending
    confirm = review("confirm_pending", read("confirm_pending").sole)
    post "#{path}/pending_actions/#{other.id}/confirm", params: { action_review: confirm }, as: :json
    expect(other.reload).to be_confirming
  end

  it "confirms a group together and only dismisses resolved cards" do
    group = PendingActionGroup.create_with_members!(chat_session: chat, member_attributes: [ { action: "cancel_job", payload: { job_id: job.id } } ])
    token = review("confirm_group", read("confirm_group").sole)
    post "#{path}/pending_action_groups/#{group.id}/confirm", params: { action_review: token }, as: :json
    expect(response).to be_successful
    expect(group.reload).to be_confirmed
    resolved = chat.pending_action_groups.create!(user:, state: "rejected")
    resolved.chat_pending_actions.create!(chat_session: chat, action: "cancel_job", state: "rejected", payload: { job_id: job.id })
    target = read("delete_group").find { |row| row["id"] == resolved.id.to_s }
    token = review("delete_group", target)
    delete "#{path}/pending_action_groups/#{resolved.id}", params: { action_review: token }, as: :json
    expect(resolved.reload.dismissed_at).to be_present
  end

  it "blocks a coding Job when Local Mode is disabled during review" do
    allow(Feature).to receive(:local_mode_enabled?).and_return(true)
    chat.update!(mode: "local")
    token = review("coding_job")
    allow(Feature).to receive(:local_mode_enabled?).and_return(false)
    post "#{path}/automation", params: { action_review: token, title: "Code", body: "Write code", repository_id: repository.id }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(Job.where(linked_chat_id: chat.id)).to be_empty
  end

  it "hides a denied automation and declines a previously prepared request" do
    allow(Feature).to receive(:local_mode_enabled?).and_return(true)
    chat.update!(mode: "local")
    token = review("coding_job")
    descriptor = McpToolRegistry.entry_for(Mcp::Tools::CreateCodingJobTool).descriptor
    Permissions::Management.new(user).deny!({
      "subject_selector_type" => "local_chat", "capability" => descriptor.capability, "operation" => descriptor.operation
    }, actor: user)
    expect(read.pluck("key")).not_to include("coding_job")
    post "#{path}/automation", params: { action_review: token, title: "Code", body: "Write code", repository_id: repository.id }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(chat.pending_actions).to be_empty
    expect(Job.where(linked_chat_id: chat.id)).to be_empty
  end
end
