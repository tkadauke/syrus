require "rails_helper"

RSpec.describe AgentQuestions::ImplementationObservability do
  let(:run) { Factories.job.initial_run }
  let(:resolution) do
    AgentQuestions::PolicyResolution::Result.new(
      eagerness: "balanced", eagerness_source: "default",
      timeout: nil, timeout_source: "default"
    )
  end

  before do
    run.step.update!(kind: "implement")
    allow(OperationalLogging).to receive(:ingest)
  end

  it "records eligibility with the resolved policy when implementation starts" do
    messages = []

    described_class.started(run:, resolution:, log: ->(message) { messages << message })

    expect(messages.sole).to include("eligible=true asked=false", "eagerness=balanced")
    expect(OperationalLogging).to have_received(:ingest).with(
      hash_including(
        message: "eligible implementation Run started",
        context: hash_including(run_id: run.id, asked_question: false, question_eagerness: "balanced")
      )
    )
  end

  it "records adoption and the batched question count" do
    described_class.asked(run:, resolution:, question_count: 2)

    expect(OperationalLogging).to have_received(:ingest).with(
      hash_including(
        message: "eligible implementation Run asked an operator question",
        context: hash_including(run_id: run.id, asked_question: true, question_count: 2)
      )
    )
  end
end
