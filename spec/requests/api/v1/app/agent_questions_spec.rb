require "rails_helper"

RSpec.describe "workflow agent questions API", type: :request do
  def parse_body = JSON.parse(response.body)
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:) }
  let(:job) do
    started_at = 2.minutes.ago
    Factories.job_with_run(repository:, user:, state: "running",
      workflow_attrs: { state: "running", started_at: },
      step_attrs: { state: "awaiting_answer", started_at: },
      run_attrs: { state: "awaiting_answer", started_at: })
  end
  let(:run) { job.initial_run }

  before { sign_in_as(user) }

  it "lists visible open workflow questions with their shared answer path" do
    question = AgentQuestion.create!(run:, asked_at: Time.current, questions: [ { "question" => "Ship it?", "options" => [ "Yes", "No" ], "multiple" => false } ])

    get "/api/v1/app/agent_questions"

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("questions")).to contain_exactly(include(
      "id" => question.id,
      "job_id" => job.id,
      "repository_slug" => repository.slug,
      "repository_path" => repository_path(repository),
      "epic" => nil,
      "app_answer_path" => "/api/v1/app/agent_questions/#{question.id}/answer"
    ))
  end

  it "returns only visible Epic summaries and each question's own repository" do
    epic = Factories.epic(repository:, user:, description: "Private details")
    job.update_columns(epic_id: epic.id, issue_body: "Long description")
    second = Factories.job(repository: Factories.repository(user:), user:)
    hidden = Factories.epic
    second.update_columns(epic_id: hidden.id)
    [ job, second ].each do |item|
      AgentQuestion.create!(run: item.initial_run, asked_at: Time.current, questions: [ { "question" => "Ready?", "options" => nil, "multiple" => false } ])
    end

    get "/api/v1/app/agent_questions"

    expect(parse_body.fetch("questions")).to contain_exactly(
      include("job_id" => job.id, "repository_path" => repository_path(repository),
              "epic" => { "number" => epic.number, "slug" => epic.slug, "title" => epic.title, "path" => epic_path(epic) }),
      include("job_id" => second.id, "repository_path" => repository_path(second.repository),
              "repository_slug" => second.repository.slug, "epic" => nil)
    )
    expect(response.body).not_to match(/Long description|Private details|#{Regexp.escape(hidden.title)}/)
  end

  it "answers through AgentQuestion and resumes its workflow" do
    question = AgentQuestion.create!(run:, asked_at: Time.current, questions: [ { "question" => "Ship it?", "options" => [ "Yes", "No" ], "multiple" => false } ])

    post "/api/v1/app/agent_questions/#{question.id}/answer", params: { answers: [ "Yes" ] }

    expect(response).to have_http_status(:ok)
    expect(question.reload.answers).to eq([ "Yes" ])
    expect(run.reload).to be_queued
    expect(run.step.reload).to be_running
    expect(run.prompt).to include("Ship it?", "Yes")
  end

  it "normalizes nested multi-select answers from form parameters" do
    question = AgentQuestion.create!(run:, asked_at: Time.current, questions: [ { "question" => "Choose paths", "options" => [ "Fast", "Safe", "Custom" ], "multiple" => true } ])

    post "/api/v1/app/agent_questions/#{question.id}/answer", params: { answers: { "0" => [ "Fast", "Safe" ] } }

    expect(response).to have_http_status(:ok)
    expect(question.reload.answers).to eq([ [ "Fast", "Safe" ] ])
  end

  it "forbids a visible read-tier member from answering" do
    question = AgentQuestion.create!(run:, asked_at: Time.current, questions: [ { "question" => "Ship it?", "options" => [ "Yes", "No" ], "multiple" => false } ])
    reader = Factories.user
    repository.repository_memberships.create!(user: reader, role: "read")
    sign_in_as(reader)

    post "/api/v1/app/agent_questions/#{question.id}/answer", params: { answers: [ "Yes" ] }

    expect(response).to have_http_status(:forbidden)
    expect(question.reload).to be_active
  end

  it "retires an awaiting-answer workflow before retrying implementation" do
    question = AgentQuestion.create!(run:, asked_at: Time.current, questions: [ { "question" => "Ship it?", "options" => [ "Yes", "No" ], "multiple" => false } ])
    workflow = run.workflow
    attach_work_unit(workflow, state: "running") unless workflow.work_unit

    post "/api/v1/app/jobs/#{job.id}/retry_implementation"

    expect(response).to have_http_status(:ok), response.body
    expect(question.reload.withdrawn_at).to be_present
    expect(workflow.reload).to be_cancelled
    expect(job.workflows.where(trigger_kind: "retry")).to exist
  end

  it "retires the waiting step and question when the Job is cancelled, and a later answer does not resume it" do
    question = AgentQuestion.create!(run:, asked_at: Time.current, questions: [ { "question" => "Ship it?", "options" => [ "Yes", "No" ], "multiple" => false } ])
    workflow = run.workflow
    attach_work_unit(workflow, state: "running") unless workflow.work_unit

    post "/api/v1/app/jobs/#{job.id}/cancel"

    expect(response).to have_http_status(:ok), response.body
    expect(workflow.reload).to be_cancelled
    expect(run.reload).to be_cancelled
    expect(run.step.reload).to be_cancelled
    expect(question.reload.withdrawn_at).to be_present
    expect(workflow.active_agent_questions?).to be(false)

    question.update_columns(withdrawn_at: nil)
    expect(AgentQuestions::Resume.call(question.reload)).to be(false)
    expect(run.reload).to be_cancelled
  end

  it "does not expose questions on jobs the user cannot see" do
    other = Factories.user
    other_repository = Factories.repository(user: other)
    other_job = Factories.job(repository: other_repository, user: other)
    AgentQuestion.create!(run: other_job.initial_run, asked_at: Time.current, questions: [ { "question" => "Secret?", "options" => nil, "multiple" => false } ])

    get "/api/v1/app/agent_questions"
    expect(parse_body.fetch("questions")).to be_empty
  end

  it "files a repair Job through the Job mutation gate" do
    user.update!(claude_oauth_token: "claude-token")
    question = AgentQuestion.create!(run:, asked_at: Time.current, questions: [ { "question" => "Which dependency?", "options" => nil, "multiple" => false } ])
    workflow = run.workflow
    attach_work_unit(workflow, state: "running") unless workflow.work_unit

    post "/api/v1/app/jobs/#{job.id}/file_question_fix"

    expect(response).to have_http_status(:ok)
    dependency = job.dependencies.includes(:depends_on_job).find_by!(satisfaction_mode: "landed")
    expect(dependency.depends_on_job).to have_attributes(kind: "direct", repository: repository)
    expect(parse_body.fetch("message")).to include(dependency.depends_on_job.slug)
    expect(question.reload.withdrawn_at).to be_present
    expect(workflow.reload).to be_cancelled
    retry_workflow = job.workflows.where(trigger_kind: "retry").order(:id).last
    expect(retry_workflow).to be_present
    expect(retry_workflow).to be_queued
    expect(job.reload).to be_queued

    dependency.depends_on_job.update!(landed_sha: "landed-fix-sha")
    dependency.depends_on_job.close_with_reason!("pr_merged")

    expect(dependency.reload).to be_execution_dependency_satisfied
    expect(job.reload).to be_queued
    expect(retry_workflow.reload.runs.active).to exist
  end

  it "files a guarded fix only for the reviewed workflow and active questions" do
    user.update!(claude_oauth_token: "claude-token")
    workflow = run.workflow
    attach_work_unit(workflow, state: "running") unless workflow.work_unit
    question = AgentQuestion.create!(run:, asked_at: Time.current, questions: [ { "question" => "Which dependency?", "options" => nil, "multiple" => false } ])
    post "/api/v1/app/jobs/#{job.id}/file_question_fix", params: {
      action_account: user.id, expected_revision: job.reload.entity_revision,
      workflow_id: workflow.id, question_ids: question.id.to_s
    }, as: :json
    expect(response).to have_http_status(:ok)
    expect(job.dependencies.find_by!(satisfaction_mode: "landed").depends_on_job).to be_direct
    expect(question.reload).not_to be_active
    expect(workflow.reload).to be_cancelled
    expect(job.workflows.where(trigger_kind: "retry", state: "queued")).to exist
  end

  it "rejects a question replaced between the action check and the execution lock" do
    question = AgentQuestion.create!(run:, asked_at: Time.current, questions: [ { "question" => "Which branch?", "options" => nil, "multiple" => false } ])
    workflow = run.workflow
    replacement = nil
    allow(Lineage).to receive(:lock_active_work!).and_wrap_original do |original, *args, **kwargs|
      unless replacement
        question.withdraw!
        replacement = AgentQuestion.create!(run:, asked_at: Time.current, questions: [ { "question" => "Which project?", "options" => nil, "multiple" => false } ])
      end
      original.call(*args, **kwargs)
    end
    post "/api/v1/app/jobs/#{job.id}/file_question_fix", params: {
      action_account: user.id, expected_revision: job.reload.entity_revision,
      workflow_id: workflow.id, question_ids: question.id.to_s
    }, as: :json
    expect(replacement).to be_present
    expect(response).to have_http_status(:conflict)
    expect(job.reload.dependencies).to be_empty
    expect(workflow.reload).to be_running
    expect(job.workflows.where(trigger_kind: "retry")).not_to exist
  end

  it "rolls back the fix Job and dependency when the retry transition fails" do
    question = AgentQuestion.create!(run:, asked_at: Time.current, questions: [ { "question" => "Which dependency?", "options" => nil, "multiple" => false } ])
    workflow = run.workflow
    attach_work_unit(workflow, state: "running") unless workflow.work_unit
    allow(RetryWorkflowEnqueuer).to receive(:call).and_return(
      RetryWorkflowEnqueuer::Result.new(workflow: nil, error: "Retry could not start.", circuit: nil)
    )

    expect {
      post "/api/v1/app/jobs/#{job.id}/file_question_fix"
    }.not_to change(Job, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(job.reload.dependencies).to be_empty
    expect(question.reload).to be_active
    expect(workflow.reload).to be_running
  end
end
