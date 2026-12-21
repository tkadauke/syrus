require "rails_helper"

RSpec.describe "answer resume interleaving", :ci_only do
  self.use_transactional_tests = false

  let(:user) { Factories.user }

  before do
    skip "MySQL row locking is required" unless ActiveRecord::Base.connection.adapter_name == "Mysql2"
  end

  after do
    next unless defined?(@job) && @job

    @job.destroy!
    complete_memory_offboarding!(@user)
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "either resumes a live attempt or cancellation settles all parked records" do
    @user = user
    @job = Factories.job(user: user)
    run = @job.initial_run
    workflow = run.workflow
    run.update!(state: "awaiting_answer")
    run.step.update!(state: "awaiting_answer")
    question = run.agent_questions.create!(
      questions: [ { "question" => "Continue?", "options" => [ "Yes" ], "multiple" => false } ],
      defaults: [ "Yes" ],
      asked_at: Time.current
    )
    allow_any_instance_of(Run).to receive(:reenqueue!)

    run_concurrent_writers([
      ->(barrier) {
        barrier.wait(:answer_or_cancel)
        AgentQuestion.find(question.id).answer!(answers: [ "Yes" ], answered_by: user, source: "web")
      },
      ->(barrier) {
        barrier.wait(:answer_or_cancel)
        WorkUnits::WorkflowCancellation.cancel!(Workflow.find(workflow.id), reason: "operator_cancelled")
      }
    ])

    expect(workflow.reload).to be_cancelled
    expect(run.reload).to be_cancelled
    expect(run.step.reload).to be_cancelled
    expect(question.reload).not_to be_active
  end

  it "resumes parked work while its Workflow is live" do
    @user = user
    @job = Factories.job(user: user)
    run = @job.initial_run
    run.update!(state: "awaiting_answer")
    run.step.update!(state: "awaiting_answer")
    question = run.agent_questions.create!(
      questions: [ { "question" => "Continue?", "options" => [ "Yes" ], "multiple" => false } ],
      defaults: [ "Yes" ],
      asked_at: Time.current
    )
    allow_any_instance_of(Run).to receive(:reenqueue!)

    expect(question.answer!(answers: [ "Yes" ], answered_by: user, source: "web")).to eq(true)
    expect(question.reload).not_to be_active
    expect(run.reload).to be_queued
    expect(run.step.reload).to be_running
    expect(run.workflow.reload).to be_running
  end

  it "closes an answered question without resuming work after its Job closes" do
    @user = user
    @job = Factories.job(user: user)
    run = @job.initial_run
    run.update!(state: "awaiting_answer")
    run.step.update!(state: "awaiting_answer")
    question = run.agent_questions.create!(
      questions: [ { "question" => "Continue?", "options" => [ "Yes" ], "multiple" => false } ],
      defaults: [ "Yes" ],
      asked_at: Time.current
    )
    @job.update_columns(state: "closed")

    expect_any_instance_of(Run).not_to receive(:reenqueue!)

    expect(question.answer!(answers: [ "Yes" ], answered_by: user, source: "web")).to eq(true)
    expect(question.reload).not_to be_active
    expect(run.reload).to be_awaiting_answer
    expect(run.step.reload).to be_awaiting_answer
    expect(run.workflow.reload).to be_running
  end
end
