require "rails_helper"

RSpec.describe "Job lifecycle actions", type: :request do
  let!(:administrator) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:repository) { Factories.repository(user:) }
  let(:job) { Factories.job_record(repository:, state: "backlog", kind: "direct", issue_number: nil, issue_body: "Check backlog") }

  before { sign_in_as(user) }

  def target(record)
    { type: "job", id: record.id.to_s, revision: record.entity_revision.to_s }
  end

  def read(operation = :discover, **arguments)
    params = { provider: "core.job_lifecycle", account: user.id, route: "/jobs", selection: [] }.merge(arguments)
    post "/api/v1/app/actions/#{operation}", params:, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["failed"]).to be(false)
    response.parsed_body.fetch("rows")
  end

  def visible(record)
    read(current: target(record)).pluck("key")
  end

  def execute(key, record, **fields)
    post "/api/v1/app/jobs/#{record.id}/#{key}",
      params: { action_account: user.id, expected_revision: record.entity_revision }.merge(fields), as: :json
  end

  it "keeps backlog release distinct from starting and returns only eligible explicit choices" do
    expect(visible(job)).to include("new_job", "use_prompt_template", "release_from_backlog", "override_planned_execution")
    expect(visible(job)).not_to include("start", "move_to_backlog")
    expect(read(:lookup, command: "release_from_backlog", query: job.slug)).to contain_exactly(include(target(job).stringify_keys))
    expect(read(:lookup, command: "start", query: job.slug)).to be_empty
    execute("release_from_backlog", job)
    expect(response).to have_http_status(:ok)
    expect(job.reload).not_to be_backlog
  end

  it "withdraws stale choices and rejects changed accounts and revisions before writing" do
    old = target(job)
    job.update!(issue_title: "Changed")
    expect(read(current: old).pluck("key")).not_to include("cancel")
    execute("cancel", job, expected_revision: old[:revision])
    expect(response).to have_http_status(:conflict)
    execute("cancel", job, action_account: -1)
    expect(response).to have_http_status(:conflict)
    expect(job.reload).to be_backlog
  end

  it "does not grant execution or expose other owners through lookup" do
    other = Factories.repository
    record = Factories.job_record(repository: other, state: "running")
    RepositoryMembership.create!(repository: other, user:, role: "read")
    expect(visible(record)).to be_empty
    expect(read(:lookup, command: "cancel", query: record.slug)).to be_empty
    execute("cancel", record)
    expect(response).to have_http_status(:conflict)
    expect(record.reload).to be_running
  end

  it "pauses and resumes active work and closes with the operator cancellation reason" do
    record = Factories.job_record(repository:, state: "running")
    expect(visible(record)).to include("pause", "cancel", "close")
    execute("pause", record)
    expect(record.reload).to be_manual_paused
    expect(visible(record)).to include("unpause")
    execute("unpause", record)
    expect(record.reload).not_to be_manual_paused
    execute("cancel", record)
    expect(record.reload.closure_reason).to eq("cancelled")
    expect(visible(record)).to include("reopen")
    expect(visible(record)).not_to include("close", "pause", "cancel")
  end

  it "reviews a failed Job without side effects and redirects restart to its replacement" do
    record = Factories.job_record(repository:, state: "failed", kind: "direct", issue_number: nil, issue_body: "Try again")
    expect(visible(record)).to include("reset", "restart")
    get "/api/v1/app/jobs/#{record.id}/action_review",
      params: { action_account: user.id, expected_revision: record.entity_revision, command: "restart" }
    expect(response).to have_http_status(:ok)
    expect(record.reload).to be_failed
    execute("restart", record)
    expect(response).to have_http_status(:created)
    expect(record.reload.closure_reason).to eq("superseded")
    expect(response.parsed_body.fetch("job").fetch("id")).not_to eq(record.id)
  end

  it "checks feature changes on approved Jobs even after choosing a target" do
    record = Factories.job_record(repository:, state: "approved")
    allow(Feature).to receive(:local_mode_enabled?).and_return(true)
    expect(visible(record)).to include("unapprove", "open_in_local_mode")
    allow(Feature).to receive(:local_mode_enabled?).and_return(false)
    allow(Feature).to receive(:coding_mode_enabled?).and_return(false)
    expect(visible(record)).not_to include("open_in_local_mode", "open_in_coding_mode", "cancel_local_mode")
    execute("open_in_local_mode", record, chat_id: 1)
    expect(response).to have_http_status(:conflict)
    expect(record.reload).to be_approved
  end

  it "starts only a ready direct Job and explains an active retry block" do
    direct = Factories.job_record(repository:, kind: "direct", issue_number: nil, issue_body: "Start me")
    expect(visible(direct)).to include("start", "move_to_backlog")
    execute("start", direct)
    expect(response).to have_http_status(:ok)
    expect(direct.reload.runs.active).to exist
    rows = read(current: target(direct))
    expect(rows).to include(include("key" => "run_again", "disabled" => I18n.t("api.job_lifecycle.run_active")))
    expect(rows.pluck("key")).not_to include("start", "move_to_backlog")
  end

  it "moves unstarted work out of the queue without closing it" do
    direct = Factories.job_record(repository:, kind: "direct", issue_number: nil, issue_body: "Later")
    execute("move_to_backlog", direct)
    expect(direct.reload).to be_backlog
    expect(direct.runs).to be_empty
  end

  it "offers both triage decisions only while waiting for a person" do
    record = Factories.job_record(repository:, state: "triaging", triaging_reason: "classifier_uncertain")
    expect(visible(record)).to include("accept_triage", "reject_triage")
    execute("reject_triage", record)
    expect(record.reload).to be_closed
    expect(visible(record)).not_to include("accept_triage", "reject_triage")
  end

  it "separates repeatable failures from restart and checks the chosen auxiliary workflow" do
    record = Factories.job_record(repository:, state: "failed")
    Workflow.create!(job: record, trigger_kind: "initial", state: "failed", finished_at: Time.current)
    expect(visible(record.reload)).to include("run_again", "retry_implementation")
    expect(visible(record)).not_to include("restart")
    record.update!(state: "implemented")
    workflow = Workflow.create!(job: record, trigger_kind: "rebase", state: "blocked")
    expect(visible(record.reload)).to include("dismiss_workflow")
    execute("workflows/#{workflow.id}/dismiss", record)
    expect(workflow.reload).to be_cancelled
    expect(visible(record.reload)).not_to include("dismiss_workflow")
  end

  it "keeps investigations separate from approval and exposes stop only during landing" do
    record = Factories.job_record(repository:, state: "implemented", investigation: true)
    expect(visible(record)).to include("close_investigation")
    expect(visible(record)).not_to include("approve", "stop_landing")
    execute("close_investigation", record)
    expect(record.reload.closure_reason).to eq(Job::INVESTIGATION_REPORTED_CLOSURE_REASON)
    landing = Factories.job_record(repository:, state: "landing", issue_number: 111)
    expect(visible(landing)).to include("stop_landing")
  end

  it "allows review without granting control over execution" do
    other = Factories.repository(auto_merge_enabled: true)
    record = Factories.job_record(repository: other, state: "implemented")
    RepositoryMembership.create!(repository: other, user:, role: "write")
    expect(visible(record)).to include("approve")
    expect(visible(record)).not_to include("pause", "close", "reset")
    expect(read(:lookup, command: "approve", query: record.slug)).to include(include(target(record).stringify_keys))
  end

  it "never substitutes the most recent local chat for a missing or withdrawn selection" do
    allow(Feature).to receive(:local_mode_enabled?).and_return(true)
    record = Factories.job_record(repository:, state: "implemented", pr_number: 23)
    first = ChatSession.create!(user:, mode: "local", title: "First")
    second = ChatSession.create!(user:, mode: "local", title: "Second")
    get "/api/v1/app/jobs/#{record.id}/action_review",
      params: { action_account: user.id, expected_revision: record.entity_revision, command: "open_in_local_mode" }
    expect(response.parsed_body.fetch("options").pluck("value")).to include(first.id.to_s, second.id.to_s)
    execute("open_in_local_mode", record)
    expect(response).to have_http_status(:conflict)
    first.update!(deleted_at: Time.current)
    execute("open_in_local_mode", record, chat_id: first.id)
    expect(response).to have_http_status(:conflict)
    execute("open_in_local_mode", record, chat_id: second.id)
    expect(record.reload.linked_chat_id).to eq(second.id)
    expect(visible(record)).to include("cancel_local_mode")
    execute("cancel_local_mode", record)
    expect(record.reload.linked_chat_id).to be_nil
  end

  it "binds a question fix to the outstanding questions and refuses a replaced question" do
    record = Factories.job_record(repository:, state: "running")
    workflow = Workflow.create!(job: record, trigger_kind: "initial", state: "running")
    step = workflow.steps.create!(kind: "implement", position: 1, state: "running")
    run = step.runs.create!(job: record, user:, trigger_kind: "initial", state: "running")
    question = AgentQuestion.create!(run:, asked_at: Time.current, questions: [ { "question" => "Which branch?", "options" => nil, "multiple" => false } ])
    expect(visible(record.reload)).to include("file_question_fix")
    get "/api/v1/app/jobs/#{record.id}/action_review",
      params: { action_account: user.id, expected_revision: record.entity_revision, command: "file_question_fix" }
    expect(response.parsed_body.fetch("options")).to include(include("value" => question.id.to_s, "workflow_id" => workflow.id))
    question.withdraw!
    AgentQuestion.create!(run:, asked_at: Time.current, questions: [ { "question" => "Which project?", "options" => nil, "multiple" => false } ])
    execute("file_question_fix", record.reload, workflow_id: workflow.id, question_ids: question.id.to_s)
    expect(response).to have_http_status(:conflict)
    expect(record.dependencies).to be_empty
  end

  it "closes with a reviewed decline reason and enforces its required evidence" do
    execute("close", job, closure_reason: "pr_merged")
    expect(response).to have_http_status(:conflict)
    execute("close", job, closure_reason: "infeasible", note: "  ")
    expect(response).to have_http_status(:unprocessable_content)
    expect(job.reload).to be_backlog
    execute("close", job, closure_reason: "infeasible", note: "Unsupported hardware")
    expect(response).to have_http_status(:ok)
    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("infeasible")
    expect(StateTransition.for_subject(job).order(:id).last.metadata).to include("closure_note" => "Unsupported hardware")
  end

  it "finds reviewable Jobs beyond a full page of read-only Jobs" do
    other = Factories.repository
    RepositoryMembership.create!(repository: other, user:, role: "read")
    Actions::Catalog::MAX.times do |i|
      Factories.job_record(repository: other, state: "implemented", issue_number: i + 1)
    end
    writable = Factories.repository(auto_merge_enabled: true)
    RepositoryMembership.create!(repository: writable, user:, role: "write")
    record = Factories.job_record(repository: writable, state: "implemented")
    expect(read(:lookup, command: "approve", query: record.slug)).to include(include(target(record).stringify_keys))
    expect(read(:lookup, command: "approve", query: "").pluck("id")).to eq([ record.id.to_s ])

    approved = Factories.job_record(repository: writable, state: "approved", issue_number: 99)
    expect(read(:lookup, command: "unapprove", query: approved.slug)).to include(include(target(approved).stringify_keys))
  end

  it "keeps explicit lookup reads bounded as the number of eligible Jobs grows" do
    context = Actions::Dispatch::Context.new(user:, route: "/jobs", current: nil, focus: nil, selection: [],
      limit: Actions::Catalog::MAX, deadline: Float::INFINITY)
    measure = lambda do |key, records|
      reads = 0
      subscriber = ->(*args) { reads += 1 if args.last[:sql].match?(/\ASELECT/i) }
      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        rows = Actions::Providers::JobLifecycle.lookup(key, "", context)
        expect(rows.pluck(:id)).to match_array(records.map { |record| record.id.to_s })
      end
      reads
    end
    repository.update!(auto_merge_enabled: true)
    records = [ Factories.job_record(repository:, state: "implemented") ]
    baseline = %w[cancel approve repair].index_with { |key| measure.call(key, records) }
    8.times { |i| records << Factories.job_record(repository:, state: "implemented", issue_number: i + 100) }
    baseline.each do |key, reads|
      # Allow one extra preload for a multi-record relation.
      expect(measure.call(key, records)).to be <= reads + 1
    end

    fail_job = lambda do |record|
      record.update!(state: "failed")
      Workflow.create!(job: record, trigger_kind: "initial", state: "failed", finished_at: Time.current)
    end
    fail_job.call(records.first)
    retry_reads = %w[run_again retry_implementation].index_with { |key| measure.call(key, records.first(1)) }
    records.drop(1).each { |record| fail_job.call(record) }
    retry_reads.each do |key, reads|
      expect(measure.call(key, records)).to be <= reads + 1
    end
  end

  it "shows a temporary coding block and keeps stale or unavailable repair operations from running" do
    allow(Feature).to receive(:coding_mode_enabled?).and_return(true)
    record = Factories.job_record(repository:, state: "implemented", branch_name: nil)
    rows = read(current: target(record))
    expect(rows).to include(include("key" => "open_in_coding_mode", "disabled" => I18n.t("api.job_actions.coding_blocked")))
    expect(rows.pluck("key")).to include("repair")
    execute("repair", record, operation: "release_lock", work_unit_id: -1)
    expect(response).to have_http_status(:conflict)
    expect(record.reload).to be_implemented
  end
end
