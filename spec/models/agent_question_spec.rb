require "rails_helper"

RSpec.describe AgentQuestion do
  let_it_be(:user) { Factories.user }
  let_it_be(:run) { Factories.job(user: user).initial_run }

  def question
    described_class.create!(
      run: run,
      questions: [
        { "question" => "Which path?", "options" => [ "Fast", "Careful" ], "multiple" => false },
        { "question" => "Targets?", "options" => [ "Web", "CLI" ], "multiple" => true },
        { "question" => "Notes?", "options" => nil, "multiple" => false }
      ],
      defaults: [ "Careful", [ "Web" ], "None" ],
      asked_at: Time.current
    )
  end

  it "accepts choice, multi-select, and free-text answers, with first answer winning" do
    record = question

    expect(record.answer!(answers: [ "A custom choice", [ "Web", "CLI" ], "Keep compatibility" ], answered_by: user, source: "web")).to eq(true)
    expect(record.answer!(answers: [ "Fast", [ "CLI" ], "Overwrite" ], answered_by: user, source: "mobile")).to eq(false)
    expect(record.reload).to have_attributes(
      answers: [ "A custom choice", [ "Web", "CLI" ], "Keep compatibility" ],
      answered_by: user,
      answer_source: "web"
    )
  end

  it "resumes an awaiting run and step in the recorded provider session" do
    record = question
    run.update!(state: "awaiting_answer")
    run.step.update!(state: "awaiting_answer")
    run.create_provider_session!(session_id: "provider-session", transcript_jsonl: "")

    expect(record.answer!(answers: [ "Careful", [ "Web" ], "None" ], answered_by: user, source: "chat_tool")).to eq(true)

    expect(run.reload).to have_attributes(state: "queued", parent_session_id: "provider-session")
    expect(run.prompt).to include("The operator answered", "A1: Careful")
    expect(run.step.reload.state).to eq("running")
  end

  # awaiting_answer is neither active nor cancellable, so cancelling the
  # Workflow left the parked Run and Step behind with the question open, and
  # answering it put the Run back in the queue under the cancelled Workflow.
  it "does not resume a Run whose Workflow was cancelled while it awaited the answer" do
    record = question
    workflow = run.workflow
    run.update!(state: "awaiting_answer")
    run.step.update!(state: "awaiting_answer")

    WorkUnits::WorkflowCancellation.cancel!(workflow, reason: "operator_cancelled")
    record.reload.answer!(answers: [ "Careful", [ "Web" ], "None" ], answered_by: user, source: "web")

    expect(workflow.reload).to be_cancelled
    expect(run.reload).to be_cancelled
    expect(run.step.reload).to be_cancelled
    expect(record.reload).to have_attributes(answered_at: nil, withdrawn_at: be_present)
  end

  it "falls back to a fresh prompt when no provider session is available" do
    record = question
    run.update!(state: "awaiting_answer")
    run.step.update!(state: "awaiting_answer")

    record.answer!(answers: [ "Careful", [ "Web" ], "Compatibility" ], answered_by: user, source: "web")

    expect(run.reload.prompt).to include("The operator answered", "A1: Careful", "A3: Compatibility")
    expect(run.parent_session_id).to be_nil
  end

  it "keeps awaiting-answer work out of retry and stale-run candidates" do
    run.workflow.update!(state: "running")
    run.update!(state: "awaiting_answer", started_at: 2.days.ago, last_heartbeat_at: 2.days.ago)
    run.step.update!(state: "awaiting_answer")

    expect(Run.active).not_to include(run)
    expect(Run.stale).not_to include(run)
    expect(run.step.awaiting_run?).to eq(false)
    expect(run.workflow).to be_running
  end

  # Regression: the resumed turn reuses the Run, so the first turn's report
  # still named it and re-blocked an agent that had finished the work.
  it "clears the answered cannot-proceed report so the resumed turn is judged on its own" do
    workflow = run.workflow
    run.job.update_columns(state: "running")
    workflow.update_columns(state: "blocked", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    run.step.update_columns(state: "blocked", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    run.update_columns(state: "blocked", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    attach_work_unit(workflow, state: "blocked")
    workflow.set_artifact!("cannot_proceed", { "reason" => "Cannot fetch the base", "run_id" => run.id, "step_id" => run.step_id })
    question = AgentQuestion.create!(run: run, questions: [ { "question" => "Cannot fetch the base. How should I continue?", "options" => nil, "multiple" => false } ], asked_at: Time.current)

    expect(question.answer!(answers: [ "Use the fetched ref" ], answered_by: user, source: "web")).to eq(true)

    expect(workflow.reload.artifact("cannot_proceed")).to be_nil
    expect(run.reload).to be_queued
  end

  it "keeps another Run's cannot-proceed report when this Run resumes" do
    workflow = run.workflow
    run.job.update_columns(state: "running")
    workflow.update_columns(state: "blocked", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    run.step.update_columns(state: "blocked", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    run.update_columns(state: "blocked", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    attach_work_unit(workflow, state: "blocked")
    other = { "reason" => "Other run", "run_id" => run.id + 1_000 }
    workflow.set_artifact!("cannot_proceed", other)
    question = AgentQuestion.create!(run: run, questions: [ { "question" => "Next?", "options" => nil, "multiple" => false } ], asked_at: Time.current)

    question.answer!(answers: [ "Go" ], answered_by: user, source: "web")

    expect(workflow.reload.artifact("cannot_proceed")).to eq(other)
  end

  it "resumes an existing cannot-proceed block through the same answer path" do
    workflow = run.workflow
    job = run.job
    job.update_columns(state: "running")
    workflow.update_columns(state: "running", started_at: 1.minute.ago)
    handler = Class.new(Steps::Base) do
      def call
        run.create_provider_session!(session_id: "blocked-provider-session", transcript_jsonl: "")
        workflow.set_artifact!("cannot_proceed", { "reason" => "A credential is missing", "run_id" => run.id, "step_id" => step.id })
        raise Steps::Base::CannotProceed, "A credential is missing"
      end
    end
    allow(Steps).to receive(:handler_for).and_call_original
    allow(Steps).to receive(:handler_for).with(run.step.kind).and_return(handler)
    unit = workflow.work_unit || attach_work_unit(workflow, state: "running")

    RunJob.perform_now(run.id)

    record = run.agent_questions.active.sole
    expect(record.questions.sole.fetch("question")).to include("A credential is missing")
    expect(run.reload).to be_blocked
    expect(workflow.reload).to be_blocked
    expect(unit.reload).to be_blocked
    expect(workflow.cleanup_workspace!).to be(false)

    expect(record.answer!(answers: [ "Use the repository credential" ], answered_by: user, source: "chat_tool")).to eq(true)

    expect(run.reload).to have_attributes(state: "queued", finished_at: nil, parent_session_id: "blocked-provider-session")
    expect(run.step.reload).to have_attributes(state: "running", finished_at: nil)
    expect(workflow.reload).to have_attributes(state: "running", finished_at: nil)
    expect(unit.reload).to have_attributes(state: "running", blocked_reason: nil)
    expect(job.reload.needs_attention_reason).to be_nil
  end
end
