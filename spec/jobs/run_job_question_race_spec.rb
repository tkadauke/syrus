require "rails_helper"

RSpec.describe RunJob do
  it "does not strand an answer that arrives before the step finishes parking" do
    run = Factories.job.initial_run
    question = AgentQuestion.create!(
      run: run, questions: [ { "question" => "Path?", "options" => nil, "multiple" => false } ],
      defaults: [ "Careful" ], answers: [ "Fast" ], asked_at: Time.current,
      answered_at: Time.current, answer_source: "web"
    )
    waiting = Class.new(Steps::Base) do
      def call
        raise Steps::Base::AwaitingOperatorAnswer
      end
    end
    allow(Steps).to receive(:handler_for).and_call_original
    allow(Steps).to receive(:handler_for).with(run.step.kind).and_return(waiting)

    described_class.perform_now(run.id)

    expect(question.reload).not_to be_active
    expect(run.reload.state).to eq("queued")
    expect(run.prompt).to include("Fast")
    expect(run.step.reload.state).to eq("running")
  end
end
