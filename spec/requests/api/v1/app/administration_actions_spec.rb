require "rails_helper"

RSpec.describe "Administration actions", type: :request do
  let(:actor) { Factories.user(admin: true) }
  let(:task) do
    MaintenanceTask.create!(definition_key: "agents_backfill", task_key: SecureRandom.hex,
      state: "pending", recurrence: "one_off", category: "backfill", title: "Agent backfill",
      summary: "Backfill agents", trigger_kind: "manual", trigger_key: "spec", required_role: "admin")
  end

  before do
    sign_in_as(actor)
  end

  def read(command = nil, query: "", **extra)
    body = { account: actor.id, route: "/admin", provider: "core.administration", selection: [], command:, query: }
    post "/api/v1/app/actions/#{command ? 'lookup' : 'discover'}", params: body.merge(extra), as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("rows")
  end

  def perform(command, target, account: actor.id)
    post "/api/v1/app/admin/operations/#{command}", params: { account:, target: }, as: :json
  end

  it "hides administrative commands and records from ordinary users" do
    Factories.user(admin: true)
    actor.update!(global_role: "user")
    expect(read).to be_empty
    expect(read("pause_user")).to be_empty
    perform("pause_user", {})
    expect(response).to have_http_status(:forbidden)
  end

  it "offers the correct console direction and explains disabled reports" do
    AppSetting.current.update!(polling_paused: true, permissions_enforced: false, runs_paused: false)
    rows = read
    expect(rows.pluck("key")).to include("resume_polling", "pause_runs", "enable_permissions")
    expect(rows.pluck("key") & %w[pause_polling resume_runs disable_permissions]).to be_empty
    expect(rows).to include(include("key" => "report_issue", "disabled" => be_present))
  end

  it "checks the actor, task state and revision before every transition" do
    target = read("start_task", query: task.id.to_s).fetch(0)
    expect(read("pause_task", query: task.id.to_s)).to be_empty
    perform("start_task", target, account: -1)
    expect(response).to have_http_status(:conflict)
    task.update!(title: "Changed")
    perform("start_task", target)
    expect(response).to have_http_status(:conflict)
    expect(task.reload.state).to eq("pending")
    expect(read(nil, current: target)).to include(include("key" => "start_task", "disabled" => be_present))
    { start_task: "running", pause_task: "paused", resume_task: "running", cancel_task: "cancelled" }.each do |key, state|
      perform(key, read(key, query: task.id.to_s).fetch(0))
      expect(response).to have_http_status(:ok)
      expect(task.reload.state).to eq(state)
      expect(AdminAction.find_by(action: key.to_s, user: actor).params).to include("target_id" => task.id)
    end
  end

  it "dismisses a pending task and refuses replay" do
    target = read("dismiss_task", query: task.id.to_s).fetch(0)
    perform("dismiss_task", target)
    expect(task.reload.state).to eq("dismissed")
    perform("dismiss_task", target)
    expect(response).to have_http_status(:conflict)
  end

  it "changes only the selected user's scheduling and preserves the audit trail" do
    user = Factories.user
    %w[pause_user resume_user].each do |key|
      row = read(key, query: user.email_address).fetch(0)
      perform(key, row)
      expect(response).to have_http_status(:ok)
      expect(user.reload.scheduling_paused?).to eq(key == "pause_user")
      expect(actor.reload.scheduling_paused?).to be(false)
    end
    expect(AdminAction.where(user: actor, action: :pause_user_scheduling).last.params).to include("target_user_id" => user.id)
  end

  it "only revokes pending invitations and rejects a stale acceptance" do
    invite = Invitation.create!(email_address: "invite@example.org", invited_by: actor)
    choice = read("revoke_invitation", query: invite.email_address).fetch(0)
    invite.accept!
    perform("revoke_invitation", choice)
    expect(response).to have_http_status(:conflict)
    expect(invite.reload).to be_accepted
    other = Invitation.create!(email_address: "other@example.org", invited_by: actor)
    perform("revoke_invitation", read("revoke_invitation", query: other.email_address).fetch(0))
    expect(Invitation.exists?(other.id)).to be(false)
  end

  it "binds force failure to an eligible job and records the operator" do
    job = Factories.job_record(state: "running")
    row = read("force_fail", query: job.id.to_s).fetch(0)
    perform("force_fail", row)
    expect(response).to have_http_status(:ok)
    expect(job.reload.state).to eq("failed")
    expect(AdminAction.find_by(user: actor, action: "force_fail").params).to include("target_id" => job.id)
  end

  it "creates a probe only for an advertised provider and system" do
    path = "/api/v1/app/admin/operations/probe_provider"
    post path, params: { account: actor.id, provider_probe: { provider: "missing", worker_os: "unknown" } }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    post "/api/v1/app/admin/operations/probe_options", params: { account: actor.id }, as: :json
    options = response.parsed_body
    input = { provider: options.fetch("providers").first, worker_os: options.fetch("systems").first }
    post path, params: { account: actor.id, provider_probe: input }, as: :json
    expect(response).to have_http_status(:accepted)
    expect(actor.provider_probes.find(response.parsed_body.fetch("id"))).to have_attributes(input)
  end

  it "finds an older blocked job beyond a full page of satisfied dependencies" do
    repo = Factories.repository(user: actor)
    waiting = Factories.job_record(repository: repo, issue_number: 1)
    pending = Factories.job_record(repository: repo, issue_number: 2)
    done = Factories.job_record(repository: repo, issue_number: 3, state: "closed")
    waiting.dependencies.create!(depends_on_job: pending, source: "manual", created_by_user: actor)
    _, initial = picker_queries("override_dependencies")
    Actions::Catalog::MAX.times do |i|
      newer = Factories.job_record(repository: repo, issue_number: i + 4)
      newer.dependencies.create!(depends_on_job: done, satisfaction_mode: "closed", source: "manual", created_by_user: actor)
    end
    expect(read("override_dependencies").pluck("id")).to include(waiting.id.to_s)
    _, grown = picker_queries("override_dependencies")
    # Two pages of dependencies plus one possible batch-level lookup.
    expect(grown).to be <= initial * 2 + 1
  end

  def picker_queries(command)
    queries = []
    record = lambda do |event|
      payload = event.payload
      queries << payload[:sql] if !payload[:cached] && payload[:sql].start_with?("SELECT")
    end
    context = Actions::Dispatch::Context.new(user: actor, route: "/admin", current: nil, focus: nil,
      selection: [], limit: Actions::Catalog::MAX, deadline: Float::INFINITY)
    rows = ActiveSupport::Notifications.subscribed(record, "sql.active_record") do
      Actions::Providers::Administration.lookup(command, "", context)
    end
    [ rows, queries.size ]
  end

  it "batches cleanup, retry and hold lookups as the picker grows" do
    add = lambda do
      job = Factories.job_with_run(user: actor, workflow_attrs: { state: "failed" },
        step_attrs: { state: "failed" }, run_attrs: { state: "failed" })
      workflow = job.workflows.first
      hold = ProviderRoutingHold.create!(workflow:, reason: "Capacity", resumption_mode: "manual",
        condition_evidence: { matched: true }, matched_scope: { source_scope: "job", source_id: job.id })
      { "cleanup_workspace" => workflow.id.to_s, "release_hold" => hold.id.to_s, "retry_step" => workflow.id.to_s }
    end
    first = add.call
    baseline = first.keys.index_with { |command| picker_queries(command).last }
    expected = [ first, *Array.new(6) { add.call } ]
    baseline.each do |command, initial|
      rows, count = picker_queries(command)
      expect(rows.pluck(:id)).to include(*expected.pluck(command))
      # Allow a batch-level lookup, never a query per additional workflow.
      expect(count).to be <= initial + 1, "#{command} grew from #{initial} to #{count} queries"
    end
  end

  it "keeps a terminal workflow with active runs out of the cleanup picker" do
    job = Factories.job_with_run(user: actor, workflow_attrs: { state: "failed" }, run_attrs: { state: "running" })
    expect(read("cleanup_workspace").pluck("id")).not_to include(job.workflows.first.id.to_s)
  end

  it "revalidates the exact dependency set before an override" do
    job = Factories.job_record
    first = Factories.job_record
    job.dependencies.create!(depends_on_job: first, source: "manual", created_by_user: actor)
    row = read("override_dependencies", query: job.id.to_s).fetch(0)
    job.dependencies.create!(depends_on_job: Factories.job_record, source: "manual", created_by_user: actor)
    perform("override_dependencies", row)
    expect(response).to have_http_status(:conflict)
    expect(job.reload.dependencies_overridden_at).to be_nil
    perform("override_dependencies", read("override_dependencies", query: job.id.to_s).fetch(0))
    expect(job.reload.dependencies_overridden_by_user).to eq(actor)
  end

  it "requires a release reason and keeps the hold linked to the actor" do
    workflow = Factories.job(user: actor).workflows.first
    hold = ProviderRoutingHold.create!(workflow:, reason: "Capacity", resumption_mode: "manual",
      condition_evidence: { matched: true }, matched_scope: { source_scope: "job", source_id: workflow.job_id })
    target = read("release_hold", query: hold.id.to_s).fetch(0)
    perform("release_hold", target)
    expect(response).to have_http_status(:bad_request)
    expect(hold.reload).to be_active
    post "/api/v1/app/admin/operations/release_hold", params: { account: actor.id, target:, reason: "Ready" }, as: :json
    expect(hold.reload).to have_attributes(status: "released", release_reason: "Ready", released_by_user: actor)
  end

  it "keeps active workspaces out of cleanup and rechecks before deletion" do
    workflow = Factories.job(user: actor).workflows.first
    query = workflow.id.to_s
    expect(read("cleanup_workspace", query:)).to be_empty
    attrs = { state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago }
    workflow.update!(attrs)
    workflow.steps.update_all(attrs)
    workflow.runs.update_all(attrs)
    row = read("cleanup_workspace", query:).fetch(0)
    perform("cleanup_workspace", row.merge("revision" => "stale"))
    expect(response).to have_http_status(:conflict)
    expect(workflow.reload.cleaned_up_at).to be_nil
    perform("cleanup_workspace", row)
    expect(workflow.reload.cleaned_up_at).to be_present
  end

  it "retries a failed step through audited recovery" do
    job = Factories.job(user: actor)
    workflow = job.workflows.first
    step = workflow.steps.find_by!(kind: "summarize")
    attrs = { state: "failed", started_at: 1.minute.ago, finished_at: Time.current }
    step.runs.create!(**attrs, job:, trigger_kind: "initial", agent_outcome: "error_max_turns")
    step.update!(attrs)
    workflow.update!(attrs)
    row = read("retry_step", query: workflow.id.to_s).fetch(0)
    step.update!(details: step.details.merge("operator_note" => "Revised"))
    expect { perform("retry_step", row) }.not_to change(RecoveryIntervention, :count)
    expect(response).to have_http_status(:conflict)
    current = read("retry_step", query: workflow.id.to_s).fetch(0)
    expect { perform("retry_step", current) }.to change(RecoveryIntervention, :count).by(1)
    expect(step.reload.state).to eq("queued")
    expect(workflow.reload.state).to eq("running")
  end

  it "exposes only downloadable retention archives and running processes" do
    archive = RetentionArchive.create!(retention_key: "run_diagnostic", pruned_before: 1.day.ago, row_count: 2, byte_size: 7)
    expect(read("download_archive", query: archive.id.to_s)).to be_empty
    archive.archive_file.attach(io: StringIO.new("archive"), filename: "test.jsonl.gz", content_type: "application/gzip")
    expect(read("download_archive", query: archive.id.to_s)).to include(include("id" => archive.id.to_s, "label" => include("test.jsonl.gz")))
    process = SpawnedProcess.create!(command: "example", hostname: "worker", kind: "agent", started_at: Time.current)
    expect(read("kill_process", query: process.id.to_s)).to include(include("id" => process.id.to_s))
    process.request_kill!(user: actor)
    expect(read("kill_process", query: process.id.to_s)).to be_empty
  end

  it "projects event identities without copying captured error details" do
    event = BrowserErrorEvent.record!(user: actor, payload: { "fingerprint" => "example", "message" => "sensitive details", "name" => "TypeError" })
    rows = read("file_job", query: event.id.to_s)
    expect(rows).to include(include("type" => "browser_error", "id" => event.id.to_s))
    expect(rows.to_json).not_to include("sensitive details")
  end

  it "does not send a report to a repository changed after review" do
    post "/api/v1/app/report_issue", params: {
      action_account: actor.id, expected_repository: "previous/repository", title: "Example"
    }, as: :json
    expect(response).to have_http_status(:conflict)
  end
end
