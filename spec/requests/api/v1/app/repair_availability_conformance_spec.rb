require "rails_helper"

RSpec.describe "Job repair availability conformance", type: :request do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:, auto_merge_enabled: true) }

  before do
    sign_in_as(user)
    allow(RunQueueResolver).to receive(:resolve_candidate).and_return(
      RunQueueResolver::Decision.new(queue_name: "runs", requirements: {}, sticky_resume: false, blocked_reason: nil, details: {})
    )
  end

  def payload(job)
    get "/api/v1/app/jobs/#{job.id}", as: :json
    expect(response).to have_http_status(:ok)
    JSON.parse(response.body)
  end

  def offered?(job, operation)
    payload(job).dig("actions", "repair_availability", operation, "available")
  end

  def finish_work_units_for(job)
    WorkUnit.joins(:work_unit_members).where(work_unit_members: { job_id: job.id }).find_each do |unit|
      unit.mark_terminal!("succeeded")
    end
  end

  def failed_attempt(cleaned_up: false, session: false)
    job = Factories.job_record(user:, repository:, state: "failed")
    workflow = Workflow.create!(job:, trigger_kind: "initial", agent_provider: job.agent_provider, state: "failed",
      started_at: 2.minutes.ago, finished_at: 1.minute.ago, cleaned_up_at: cleaned_up ? Time.current : nil)
    step = workflow.steps.create!(kind: "implement", position: 1, state: "failed", finished_at: 1.minute.ago)
    run = step.runs.create!(job:, trigger_kind: "initial", agent_provider: job.agent_provider, state: "failed", finished_at: 1.minute.ago)
    ProviderSession.create!(resumable: run, run:, session_id: "session-1", provider: job.agent_provider) if session
    [ job, workflow, run ]
  end

  def implementation_retry_job
    job = Factories.job(repository:, user:)
    job.update!(state: "failed")
    job.initial_run.update!(state: "failed", finished_at: 1.minute.ago)
    job.latest_workflow.update!(state: "failed", finished_at: 1.minute.ago)
    finish_work_units_for(job)
    job
  end

  # Each row is generated twice: one state accepted by the real request
  # executor and one state it refuses. Compare that result with the operation
  # entry serialized by the Job-detail request in the same state.
  {
    "retry_step" => {
      available: -> { failed_attempt },
      unavailable: -> { failed_attempt(cleaned_up: true) },
      request: ->(records) { post "/api/v1/app/jobs/#{records[0].id}/workflows/#{records[1].id}/retry_step", as: :json }
    },
    "resume_session" => {
      available: -> { failed_attempt(session: true) },
      unavailable: -> { failed_attempt },
      request: ->(records) { post "/api/v1/app/jobs/#{records[0].id}/resume", params: { source_run_id: records[2].id }, as: :json }
    },
    "answer_question" => {
      available: -> {
        job, _workflow, run = failed_attempt
        question = AgentQuestion.create!(run:, asked_at: Time.current,
          questions: [ { "question" => "Ship it?", "options" => [ "Yes", "No" ], "multiple" => false } ])
        [ job, question ]
      },
      unavailable: -> {
        job, _workflow, run = failed_attempt
        question = AgentQuestion.create!(run:, asked_at: Time.current, answered_at: Time.current, answers: [ "Yes" ],
          questions: [ { "question" => "Ship it?", "options" => [ "Yes", "No" ], "multiple" => false } ])
        [ job, question ]
      },
      request: ->(records) { post "/api/v1/app/agent_questions/#{records[1].id}/answer", params: { answers: [ "Yes" ] }, as: :json }
    },
    "new_attempt" => {
      available: -> { [ implementation_retry_job ] },
      unavailable: -> { [ Factories.job_record(user:, repository:, state: "implemented") ] },
      request: ->(records) { post "/api/v1/app/jobs/#{records[0].id}/retry_implementation", as: :json }
    },
    "approve" => {
      available: -> { [ Factories.job_record(user:, repository:, state: "implemented") ] },
      unavailable: -> {
        disabled = Factories.repository(user:, auto_merge_enabled: false)
        [ Factories.job_record(user:, repository: disabled, state: "implemented") ]
      },
      request: ->(records) {
        job = records[0]
        post "/api/v1/app/jobs/#{job.id}/approve", params: { expected_revision: job.reload.entity_revision }, as: :json
      }
    },
    "reopen" => {
      available: -> {
        job = Factories.job_record(user:, repository:)
        job.close_with_reason!("cancelled")
        [ job ]
      },
      unavailable: -> { [ Factories.job_record(user:, repository:) ] },
      request: ->(records) { post "/api/v1/app/jobs/#{records[0].id}/reopen", as: :json }
    }
  }.each do |operation, generated|
    %i[available unavailable].each do |state|
      it "matches #{operation} availability to executor acceptance in the generated #{state} state" do
        records = instance_exec(&generated.fetch(state))
        job = records[0]
        offered = offered?(job, operation)

        instance_exec(records, &generated.fetch(:request))
        accepted = response.status.in?(200..299)

        expect(offered).to eq(accepted), response.body
        expect(offered).to eq(state == :available)
      end
    end
  end

  it "keeps every reserved operation hidden while it has no executor" do
    job = Factories.job_record(user:, repository:)
    entries = payload(job).dig("actions", "repair_availability")
    executable = %w[
      retry_step retry_from_source resume_session answer_question repair_ci new_attempt rebase
      release_lock recheck_external reconcile break_glass approve reopen
    ]
    reserved = Repairs::Availability::OPERATIONS - executable

    expect(entries.keys).to match_array(Repairs::Availability::OPERATIONS)
    expect(entries.values).to all(include("operation", "status", "available", "message"))
    expect(entries.values_at(*reserved)).to all(include("status" => "hidden", "available" => false, "reason_code" => "not_applicable"))
  end
end
