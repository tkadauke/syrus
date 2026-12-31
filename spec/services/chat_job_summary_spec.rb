require "rails_helper"

RSpec.describe ChatJobSummary do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let(:chat) { ChatSession.create!(user: user, repository: repository, last_message_at: Time.current) }

  def summary
    described_class.for(chat_sessions: [ chat ], user: user).fetch(chat.id)
  end

  def proposal_for(job)
    ChatProposal.create!(
      chat_session: chat,
      repository: repository,
      job: job,
      kind: "job",
      state: "confirmed",
      slug: "job-#{job.id}",
      title: "Job #{job.id}",
      body: "Implement it.",
      provider_setting: "default"
    )
  end

  it "associates confirmed proposal Jobs and only a Job's earliest active discussion chat" do
    proposed_job = Factories.job_record(user: user, repository: repository)
    discussion_job = Factories.job_record(user: user, repository: repository)
    later_chat = ChatSession.create!(user: user, repository: repository)
    proposal_for(proposed_job)
    Workflow.create!(job: proposed_job, trigger_kind: "initial", state: "running")
    ChatAttachment.create!(chat_session: chat, attachable: discussion_job, attached_at: 2.minutes.ago)
    Workflow.create!(job: discussion_job, trigger_kind: "initial", state: "running")
    ChatAttachment.create!(chat_session: later_chat, attachable: discussion_job, attached_at: 1.minute.ago)

    expect(summary[:jobs].pluck(:id)).to contain_exactly(proposed_job.id, discussion_job.id)
    expect(described_class.for(chat_sessions: [ later_chat ], user: user).fetch(later_chat.id, { jobs: [] })[:jobs]).to be_empty
  end

  # The sidebar reads four workflow columns and two step columns to render a
  # status pill, but used to load whole rows -- including workflows.artifacts,
  # which averages 152KB in production and exceeds 11MB at the tail. That made
  # a chat list cost seconds of transfer and parsing for data it discards.
  it "never loads the artifacts column when summarizing" do
    job = Factories.job_record(user: user, repository: repository, state: "running")
    proposal_for(job)
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running", started_at: 1.minute.ago)
    workflow.update!(artifacts: { "bulky" => "x" * 50_000 })
    Step.create!(workflow: workflow, kind: "implement", state: "running", position: 1)

    selected = []
    counter = ->(_name, _start, _finish, _id, payload) do
      sql = payload[:sql].to_s
      # Quote-agnostic: the test database quotes identifiers differently
      # from production, and matching only backticks silently matched nothing.
      selected << sql if sql.match?(/\bFROM\s+.?workflows.?\b/i) || sql.match?(/\bFROM\s+.?steps.?\b/i)
    end

    row = nil
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { row = summary }

    expect(selected).to be_present
    # The status pill still renders from the narrowed columns.
    expect(row[:jobs].first[:step]).to eq("implement")
    expect(row[:jobs].first[:group]).to eq("running")
    # ...and no query pulled the artifacts column.
    expect(selected.grep(/artifacts/)).to be_empty
    expect(selected.grep(/SELECT\s+.?workflows.?\.\*/i)).to be_empty
  end

  # A long-lived chat links hundreds of Jobs with long workflow histories;
  # loading all of it built ~36,000 Step objects per sidebar load in
  # production. Only active workflows and steps can affect a row.
  it "instantiates only active workflows and steps, and no retry attempt rows" do
    job = Factories.job_record(user: user, repository: repository, state: "running")
    proposal_for(job)
    3.times do |index|
      done = Workflow.create!(job: job, trigger_kind: "initial", state: "succeeded", created_at: (10 - index).minutes.ago, finished_at: Time.current)
      4.times { |position| Step.create!(workflow: done, kind: "implement", state: "succeeded", position: position + 1) }
      AutoRetryAttempt.create!(job: job, workflow: done, agent_provider: "codex", failure_classification: "transient",
        retry_kind: "retry_workflow", attempt_number: index + 1, scheduled_at: 1.hour.ago, performed_at: 1.hour.ago)
    end
    active = Workflow.create!(job: job, trigger_kind: "initial", state: "running", started_at: 1.minute.ago)
    Step.create!(workflow: active, kind: "implement", state: "succeeded", position: 1)
    Step.create!(workflow: active, kind: "summarize", state: "running", position: 2)

    instantiated = Hash.new(0)
    counter = ->(_name, _start, _finish, _id, payload) { instantiated[payload[:class_name]] += payload[:record_count] }
    row = nil
    ActiveSupport::Notifications.subscribed(counter, "instantiation.active_record") { row = summary }

    expect(row[:jobs].first).to include(group: "running", step: "summarize")
    expect(instantiated["Workflow"]).to eq(1)
    expect(instantiated["Step"]).to eq(1)
    expect(instantiated["AutoRetryAttempt"]).to eq(0)
  end

  it "counts implementation workflows but excludes landing and CI repair" do
    active = Factories.job_record(user: user, repository: repository, state: "running")
    landing = Factories.job_record(user: user, repository: repository, state: "landing")
    repair = Factories.job_record(user: user, repository: repository, state: "running")
    [ active, landing, repair ].each { |job| proposal_for(job) }
    Workflow.create!(job: active, trigger_kind: "initial", state: "running", started_at: 3.minutes.ago)
    Workflow.create!(job: landing, trigger_kind: "auto_merge", state: "running", started_at: 2.minutes.ago)
    Workflow.create!(job: repair, trigger_kind: "ci_failure", state: "queued")

    landing_row = summary[:jobs].find { |row| row[:id] == landing.id }
    expect(landing_row).to include(group: "ready", step: "auto_merge", work_status: include(effective_state: "landing"))
    expect(summary[:active_count]).to eq(1)
    expect(summary[:jobs].index_by { |row| row[:id] }.fetch(active.id)[:group]).to eq("running")
    expect(summary[:jobs].pluck(:id)).not_to include(repair.id)
  end

  it "ignores stale workflows and pending retries on closed Jobs while counting their Epic outcomes" do
    epic = Factories.epic(user:, repository:)
    ready = Factories.job_record(user:, repository:, epic:, state: "approved")
    merged = Factories.job_record(user:, repository:, epic:, issue_number: 43, state: "running")
    cancelled = Factories.job_record(user:, repository:, epic:, issue_number: 44, state: "failed")
    [ ready, merged, cancelled ].each { |job| proposal_for(job) }
    Workflow.create!(job: merged, trigger_kind: "initial", state: "running")
    failed = Workflow.create!(job: cancelled, trigger_kind: "initial", state: "failed")
    AutoRetryAttempt.create!(job: cancelled, workflow: failed, agent_provider: "codex", failure_classification: "transient",
      retry_kind: "retry_workflow", attempt_number: 1, scheduled_at: 5.minutes.from_now)
    merged.update_columns(state: "closed", closure_reason: "pr_merged")
    cancelled.update_columns(state: "closed", closure_reason: "cancelled")

    result = summary
    expect(result).to include(active_count: 0, outcome: "ready")
    expect(result[:jobs].pluck(:id)).to eq([ ready.id ])
    stages = [ ready, merged, cancelled ].map { |job| App::WorkStatus.classify(job.state, job.closure_reason).fetch(:effective_state) }
    expect(result.dig(:epics, epic.id)).to include(total: stages.size, state_counts: stages.tally)
  end

  it "keeps a terminal failure running while an automatic retry is pending" do
    job = Factories.job_record(user: user, repository: repository, state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed", finished_at: Time.current)
    proposal_for(job)
    AutoRetryAttempt.create!(job: job, workflow: workflow, agent_provider: "codex", failure_classification: "transient", retry_kind: "retry_workflow", attempt_number: 1, scheduled_at: 5.minutes.from_now)

    expect(summary).to include(active_count: 1, outcome: nil)
    expect(summary[:jobs].first[:group]).to eq("running")
  end

  it "shows the worst unread outcome and clears outcomes read after completion" do
    ready = Factories.job_record(user: user, repository: repository, state: "implemented", updated_at: 1.minute.ago)
    failed = Factories.job_record(user: user, repository: repository, state: "failed", updated_at: Time.current)
    proposal_for(ready)
    proposal_for(failed)
    participant = chat.chat_participants.find_by!(user: user)
    participant.update_columns(last_read_at: 2.minutes.ago)

    expect(summary[:outcome]).to eq("failed")
    participant.update_columns(last_read_at: 1.minute.from_now)
    expect(summary[:outcome]).to be_nil
  end

  it "references shared Epic progress from compact Job rows" do
    epic = Factories.epic(user: user, repository: repository, title: "Compact activity")
    job = Factories.job_record(user: user, repository: repository, epic: epic, state: "running")
    Factories.job_record(user: user, repository: repository, epic: epic, state: "implemented", issue_number: 43)
    Factories.job_record(user: user, repository: repository, epic: epic, state: "approved", issue_number: 44)
    Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic", issue_number: 45)
    proposal_for(job)
    Workflow.create!(job: job, trigger_kind: "initial", state: "queued")

    expect(summary[:jobs].first).to include(epic_id: epic.id)
    expect(summary[:jobs].first).not_to have_key(:epic)
    expect(summary[:epics]).to eq(
      epic.id => {
        id: epic.id,
        slug: epic.slug,
        title: "Compact activity",
        total: 4,
        state_counts: { "running" => 1, "implemented" => 1, "approved" => 1, "blocked_by_epic" => 1 },
        needs_attention: false
      }
    )
  end

  it "normalizes landed and not-needed outcomes in shared Epic progress" do
    epic = Factories.epic(user: user, repository: repository)
    active = Factories.job_record(user: user, repository: repository, epic: epic, state: "running")
    Factories.job_record(user: user, repository: repository, epic: epic, state: "closed", closure_reason: "pr_merged", issue_number: 43)
    Factories.job_record(user: user, repository: repository, epic: epic, state: "closed", closure_reason: "external_pr_merged", issue_number: 44)
    Factories.job_record(user: user, repository: repository, epic: epic, state: "closed", closure_reason: "not_needed", issue_number: 45)
    Factories.job_record(user: user, repository: repository, epic: epic, state: "landing", issue_number: 46)
    Factories.job_record(user: user, repository: repository, epic: epic, state: "no_change_needed", issue_number: 47)
    Factories.job_record(user: user, repository: repository, epic: epic, state: "closed", closure_reason: "cancelled", issue_number: 48)
    proposal_for(active)
    Workflow.create!(job: active, trigger_kind: "initial", state: "queued")

    progress = summary.dig(:epics, epic.id)
    expect(progress[:state_counts]).to include("merged" => 2, "no_change_needed" => 2)
    stages = epic.jobs.map { |job| App::WorkStatus.classify(job.state, job.closure_reason).fetch(:effective_state) }
    expect(progress).to include(total: stages.size, state_counts: stages.tally)
  end

  it "keeps exhausted retries distinct from unrecognized closures and excludes inaccessible work" do
    epic = Factories.epic(user:, repository:)
    active = Factories.job_record(user:, repository:, epic:, state: "approved")
    proposal_for(active)
    Factories.job_record(user:, repository:, epic:, issue_number: 43, state: "closed", closure_reason: "repair_exhausted")
    Factories.job_record(user:, repository:, epic:, issue_number: 44, state: "closed").update_column(:closure_reason, "unknown_reason")
    hidden = Factories.job_record(user:, repository:, epic:, issue_number: 45, state: "failed")
    proposal_for(hidden)
    allow(Job).to receive(:visible_to).and_call_original
    allow(Job).to receive(:visible_to).with(user).and_return(Job.where.not(id: hidden.id))
    expect(summary[:jobs].pluck(:id)).to eq([ active.id ])
    expect(summary.dig(:epics, epic.id)).to include(total: 3, state_counts: { "approved" => 1, "gave_up" => 1, "closed" => 1 })
  end

  it "marks shared Epic progress when a non-failed child needs attention" do
    epic = Factories.epic(user: user, repository: repository)
    job = Factories.job_record(user: user, repository: repository, epic: epic, state: "running", needs_attention: true)
    proposal_for(job)
    Workflow.create!(job: job, trigger_kind: "initial", state: "queued")

    expect(summary.dig(:epics, epic.id, :needs_attention)).to be(true)
  end
end
