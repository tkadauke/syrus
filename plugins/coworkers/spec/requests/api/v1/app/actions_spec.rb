require "rails_helper"

RSpec.describe "Coworker Actions", type: :request do
  let(:owner) do
    Factories.user(admin: true) unless User.exists?
    Factories.user(admin: false)
  end
  let(:plugin) { PluginRecord.find_by!(name: "coworkers") }
  let(:repository) { Factories.repository(user: owner) }
  let!(:coworker) { Coworkers::Coworker.create!(owner_user: owner, name: "Robin", handle: "robin-actions", workspace_repo: "https://github.com/#{repository.owner}/#{repository.name}.git") }
  let(:context) { { provider: "coworkers.controls", account: owner.id, route: "/coworkers", selection: [] } }

  before do
    plugin.update!(enabled: true)
    sign_in_as(owner)
  end

  def rows(key = nil, **changes)
    path = key ? "lookup" : "discover"
    post "/api/v1/app/actions/#{path}", params: context.merge(command: key, query: "").merge(changes), as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("failed" => false)
    response.parsed_body.fetch("rows")
  end

  def binding_for(key)
    row = rows(key).sole
    { command: key, action_account: owner.id, action_type: row.fetch("type"), action_target: row.fetch("id"), action_revision: row.fetch("revision") }
  end

  it "scopes discovery and lookup to the published record, owner and route" do
    other = Coworkers::Coworker.create!(owner_user: Factories.user, name: "Other", handle: "other-actions", workspace_repo: coworker.workspace_repo)
    expect(rows("update").pluck("id")).to eq([ coworker.id.to_s ])
    expect(rows(route: "/chats")).to be_empty
    current = rows("update").sole.except("label")
    expect(rows(route: "/coworkers/#{other.id}", current:)).to be_empty
    expect(rows(route: "/coworkers/#{coworker.id}", current:).pluck("key")).to include("destroy", "create_chat", "create_schedule")
    coworker.update!(state: "archived")
    expect(rows(route: "/coworkers/#{coworker.id}", current:)).to be_empty
    expect(rows.pluck("key")).to contain_exactly("restore", "create")
  end

  it "rejects changed revisions and archives and restores through the branch lifecycle" do
    path = "/api/v1/app/coworkers/#{coworker.id}"
    stale = binding_for("destroy")
    coworker.update!(name: "Renamed")
    delete path, params: stale
    expect(response).to have_http_status(:conflict)
    expect(coworker.reload.state).to eq("active")
    delete path, params: binding_for("destroy")
    expect(response).to have_http_status(:ok)
    expect(coworker.reload.state).to eq("archived")
    post "#{path}/restore", params: binding_for("restore")
    expect(coworker.reload.state).to eq("paused")
  end

  it "binds the active owned chat and agent, including the selected reply policy" do
    chat = ChatSession.create!(user: owner, title: "Workshop")
    ChatSession.create!(user: Factories.user, title: "Not mine")
    path = "/api/v1/app/chats/#{chat.id}/agents/#{coworker.id}"
    add = binding_for("add_to_chat")
    post path, params: add
    expect(response).to have_http_status(:created)
    agent = coworker.chat_agents.sole
    expect(agent.chat_session).to eq(chat)
    expect(rows("add_to_chat")).to be_empty
    remove = binding_for("remove_from_chat")
    expect { patch path, params: binding_for("update_chat_agent") }.to change { agent.reload.after_reply }
    delete path, params: remove
    expect(response).to have_http_status(:conflict)
    delete path, params: binding_for("remove_from_chat")
    expect(coworker.chat_agents.reload).to be_empty
    chat.update!(deleted_at: Time.current)
    expect(rows("add_to_chat")).to be_empty
  end

  it "restricts schedule operations by state and rejects changed repository permissions" do
    path = "/api/v1/app/coworkers/#{coworker.id}/schedules"
    post path, params: binding_for("create_schedule").merge(schedule: { name: "Daily", prompt: "Report", kind: "cron", schedule_input: "Every day at 9:00 AM" })
    expect(response).to have_http_status(:created)
    task = coworker.schedules.sole
    path += "/#{task.id}"
    expect(rows("fire_schedule").sole.fetch("id")).to eq("#{coworker.id}:#{task.id}")
    expect(rows("resume_schedule")).to be_empty
    patch path, params: binding_for("update_schedule").merge(schedule: { name: "Renamed" })
    expect(task.reload.name).to eq("Renamed")
    post "#{path}/pause", params: binding_for("pause_schedule")
    expect(task.reload).to be_paused
    expect(rows("pause_schedule")).to be_empty
    post "#{path}/resume", params: binding_for("resume_schedule")
    expect(task.reload).to be_active
    pause = binding_for("pause_schedule")
    repository.update!(archived_at: Time.current)
    post "#{path}/pause", params: pause
    expect(response).to have_http_status(:conflict)
    expect(rows("fire_schedule")).to be_empty
  end

  it "opens only pending decisions and retries the selected failed workspace link" do
    chat = ChatSession.create!(user: owner, repository:, title: "Work")
    link = Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main", unsaved_workspace_branch: "coworkers/chat/retry")
    pending = chat.pending_actions.create!(action: "coworker_tool_call", requested_by: "agent",
      payload: { "tool_name" => "ask_user_question", "arguments" => {}, "approval_policy" => "queue", "approval_inbox" => true })
    post "/api/v1/app/coworkers/action_check", params: binding_for("approve")
    expect(response).to have_http_status(:no_content)
    expect(pending.reload).to be_pending
    post "/api/v1/app/coworkers/#{coworker.id}/approvals/#{pending.id}/reject", params: binding_for("reject")
    expect(pending.reload).to be_rejected
    expect(rows("approve")).to be_empty
    second = chat.pending_actions.create!(action: "coworker_tool_call", requested_by: "agent", payload: pending.payload)
    post "/api/v1/app/coworkers/#{coworker.id}/approvals/#{second.id}/approve", params: binding_for("approve")
    expect(response).to have_http_status(:accepted)
    expect(second.reload).to be_confirming
    retry_save = binding_for("retry_workspace_save")
    expect {
      post "/api/v1/app/coworkers/#{coworker.id}/workspace/retry", params: retry_save.merge(chat_id: link.id)
    }.to have_enqueued_job(Coworkers::WorkspaceSaveRetryJob)
    link.update!(unsaved_workspace_branch: nil)
    expect(rows("retry_workspace_save")).to be_empty
  end

  it "rechecks the attempt state and account at the cleanup screen" do
    attempt = Coworkers::ProvisioningAttempt.create!(owner_user: owner, idempotency_key: "retry",
      remote_owner: "acme", remote_name: "homes", handle: "retry", branch: "coworkers/retry", state: "cleanup_pending")
    path = "/api/v1/app/coworkers/provisioning_attempts/#{attempt.id}"
    retry_params = binding_for("retry_provisioning_cleanup")
    expect { post "#{path}/retry", params: retry_params }.to have_enqueued_job(Coworkers::ProvisioningCleanupJob).with(attempt.id)
    attempt.update!(state: "manual_attention")
    post "#{path}/retry", params: retry_params
    expect(response).to have_http_status(:conflict)
    ack = binding_for("acknowledge_provisioning_cleanup")
    post "#{path}/acknowledge", params: ack.merge(action_account: 0)
    expect(response).to have_http_status(:conflict)
    post "#{path}/acknowledge", params: ack
    expect(attempt.reload.acknowledged_by).to eq(owner)
  end

  it "withdraws discovery and execution after disablement" do
    chat = binding_for("create_chat")
    plugin.update!(enabled: false)
    post "/api/v1/app/actions/discover", params: context, as: :json
    expect(response).to have_http_status(:conflict)
    expect { post "/api/v1/app/coworkers/#{coworker.id}/chats", params: chat }.not_to change(ChatSession, :count)
    expect(response).not_to be_successful
  end

  it "checks team access again before opening a chat and never changes the selected workspace" do
    shared = Factories.repository
    coworker.update!(workspace_repo: shared.remote_url)
    team = Team.create!(name: "Shared workspace")
    team.team_repositories.create!(repository: shared, role: "write")
    membership = team.team_memberships.create!(user: owner, role: "member")
    path = "/api/v1/app/coworkers/#{coworker.id}/chats"
    chat = binding_for("create_chat")
    post path, params: chat
    expect(response).to have_http_status(:created)
    expect(coworker.chats.sole.repository).to eq(shared)
    post path, params: chat
    expect(response).to have_http_status(:conflict)
    chat = binding_for("create_chat")
    membership.destroy!
    post path, params: chat
    expect(response).to have_http_status(:conflict)
    expect(rows.pluck("key") & %w[create_schedule create_chat]).to be_empty
  end

  it "checks create and edit handoffs and uses the saved workspace for the remote check" do
    post "/api/v1/app/coworkers/action_check", params: { command: "create", action_account: owner.id }
    expect(response).to have_http_status(:no_content)
    patch "/api/v1/app/coworkers/#{coworker.id}", params: binding_for("update").merge(name: "New name", handle: coworker.handle)
    expect(coworker.reload.name).to eq("New name")
    remote = instance_double(Coworkers::RemoteWorkspace, test_push_access!: true)
    allow(Coworkers::RemoteWorkspace).to receive(:new).and_call_original
    allow(Coworkers::RemoteWorkspace).to receive(:new).with(owner: repository.owner, name: repository.name, user: owner).and_return(remote)
    post "/api/v1/app/coworkers/test_remote", params: binding_for("test_remote").merge(workspace_repo: "invalid")
    expect(response).to have_http_status(:ok)
    expect(remote).to have_received(:test_push_access!)
  end

  it "restricts autonomy to existing automatic Job grants and consumes their revisions" do
    path = "/api/v1/app/coworkers/#{coworker.id}"
    expect(rows("disable_autonomy")).to be_empty
    patch "#{path}/grants", params: binding_for("update_grant").merge(
      capability: "coworker.jobs.retry", approval_policy: "auto", scope: repository.id, confirmed: true, constraints: { mode: "enabled" })
    expect(response).to have_http_status(:no_content)
    disable = binding_for("disable_autonomy")
    post "#{path}/autonomy/disable", params: disable
    expect(response.parsed_body.fetch("revoked")).to be_positive
    expect(rows("disable_autonomy")).to be_empty
    post "#{path}/autonomy/disable", params: disable
    expect(response).to have_http_status(:conflict)
  end

  it "restricts environment handoffs to the administrator and preserves the reasoned workflow" do
    environment = Coworkers::Environment.create!(coworker:, state: "active")
    revision = environment.revisions.create!(number: 1, state: "active", source_digest: "sha256:#{'d' * 64}")
    environment.update!(active_revision: revision)
    expect(rows("environment_action")).to be_empty
    owner.update!(global_role: "admin")
    action = binding_for("environment_action")
    post "/api/v1/app/coworkers/action_check", params: action
    expect(response).to have_http_status(:no_content)
    expect(environment.reload.state).to eq("active")
    post "/api/v1/app/coworkers/#{coworker.id}/environment/actions", params: action.merge(
      action_key: "reset_coworker_environment", reason: "Return to the standard base", payload: {}), as: :json
    expect(response).to have_http_status(:ok)
    expect(environment.reload.state).to eq("draft")
  end

  it "explains an in-flight turn and rejects an old choice while busy" do
    chat = ChatSession.create!(user: owner, title: "Working")
    Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    archive = binding_for("destroy")
    current = rows("update").sole.except("label")
    chat.update!(turn_in_flight: true)
    expect(rows("destroy").sole).to include("type" => "coworkers.busy", "label" => include(I18n.t("api.coworkers.action_busy")))
    row = rows(route: "/coworkers/#{coworker.id}", current:).find { |item| item["key"] == "destroy" }
    expect(row.fetch("disabled")).to be_present
    delete "/api/v1/app/coworkers/#{coworker.id}", params: archive
    expect(response).to have_http_status(:conflict)
    expect(coworker.reload.state).to eq("active")
  end

  it "fires the chosen schedule through its owner and rejects a completed one-shot" do
    task = coworker.schedules.create!(user: owner, repository:, name: "Once", prompt: "Review",
      kind: "one_shot", fire_at: 1.hour.from_now, pr_pileup_policy: "skip", auto_approve_mode: "never")
    path = "/api/v1/app/coworkers/#{coworker.id}/schedules/#{task.id}/fire_now"
    fire = binding_for("fire_schedule")
    post path, params: fire
    expect(response.parsed_body).to include("fired" => true)
    expect(Job.find(response.parsed_body.fetch("job_id"))).to have_attributes(scheduled_task_id: task.id, origin_id: coworker.id.to_s)
    post path, params: fire
    expect(response).to have_http_status(:conflict)
  end

  it "keeps idle coworkers selectable when another coworker has a running background step" do
    idle = Coworkers::Coworker.create!(owner_user: owner, name: "Idle", handle: "idle", workspace_repo: coworker.workspace_repo)
    job = Job.create!(user: owner, repository:, kind: "coworker_task", priority: "low", origin: "coworkers",
      origin_id: coworker.id.to_s, issue_title: "Background work", issue_body: "Review")
    step = Coworkers::Workflow.instantiate(job:).steps.find_by!(kind: "coworker_run")
    step.update!(state: "running")
    targets = rows("destroy").index_by { |row| row["id"] }
    expect(targets.fetch(coworker.id.to_s)).to include("type" => "coworkers.busy")
    expect(targets.fetch(idle.id.to_s)).to include("type" => "coworkers.coworker")
    current = rows("update").first.except("label")
    expect(rows(route: "/coworkers/#{coworker.id}", current:).find { |row| row["key"] == "destroy" }.fetch("disabled")).to be_present
  end

  it "narrows both dimensions of chat membership before the result limit" do
    40.times do |i|
      Coworkers::Coworker.create!(owner_user: owner, name: "Member #{i}", handle: "member-#{i}", workspace_repo: coworker.workspace_repo)
      ChatSession.create!(user: owner, title: "Discussion #{i}")
    end
    last = Coworkers::Coworker.create!(owner_user: owner, name: "Robin", handle: "last-member", workspace_repo: coworker.workspace_repo)
    chat = ChatSession.create!(user: owner, title: "Planning meeting")
    query = "@last-member planning"
    pair = "#{last.id}:#{chat.id}"
    expect(rows("add_to_chat", query:).pluck("id")).to eq([ pair ])
    expect(rows("add_to_chat", query: "planning last-member").pluck("id")).to eq([ pair ])
    last.chat_agents.create!(chat_session: chat, added_by_user: owner, after_reply: "quiet")
    %w[remove_from_chat update_chat_agent].each do |key|
      expect(rows(key, query: "@last-member ##{chat.id}").pluck("id")).to eq([ pair ])
    end
  end

  it "keeps autonomy lookup queries independent of roster size" do
    grant = lambda do |member|
      member.permission_rules.update!(capability: "coworker.jobs.retry", approval_policy: "auto", actor: owner,
        scope: repository.id, constraints: { mode: "enabled" })
    end
    measure = lambda do
      reads = 0
      count = ->(*args) { reads += 1 if args.last[:sql].match?(/SELECT.*permission_rules/i) }
      ActiveSupport::Notifications.subscribed(count, "sql.active_record") do
        targets = Coworkers::Actions.new(owner).choices("disable_autonomy", "", 40)
        expect(targets.pluck(:id)).to match_array(Coworkers::Coworker.where(owner_user: owner).ids.map(&:to_s))
      end
      reads
    end
    grant.call(coworker)
    baseline = measure.call
    5.times do |i|
      grant.call(Coworkers::Coworker.create!(owner_user: owner, name: "Helper #{i}", handle: "helper-#{i}", workspace_repo: coworker.workspace_repo))
    end
    expect(measure.call).to be <= baseline
  end

  {
    schedule: ->(task) { task.update!(prompt: "Replacement") },
    coworker: ->(_task) { coworker.update!(name: "Changed") }
  }.each do |subject_name, edit|
    it "rejects an intervening #{subject_name} edit after schedule selection but before the locked fire" do
      task = coworker.schedules.create!(user: owner, repository:, name: "Once", prompt: "Review",
        kind: "one_shot", fire_at: 1.hour.from_now, pr_pileup_policy: "skip", auto_approve_mode: "never")
      fire = binding_for("fire_schedule")
      # Interleave an edit at the scheduler boundary, after the controller preflight.
      allow(ScheduledTasks::Fire).to receive(:new).and_wrap_original do |original, *args, **kwargs|
        instance_exec(task, &edit)
        original.call(*args, **kwargs)
      end
      expect {
        post "/api/v1/app/coworkers/#{coworker.id}/schedules/#{task.id}/fire_now", params: fire
      }.not_to change(Job, :count)
      expect(response).to have_http_status(:conflict)
      expect(task.reload).not_to be_fired
    end
  end
end
