require "rails_helper"

RSpec.describe AgentQuestions::ImplementationObservability do
  let_it_be(:run) { Factories.job.initial_run }
  let(:resolution) do
    AgentQuestions::PolicyResolution::Result.new(
      eagerness: "balanced", eagerness_source: "default",
      timeout: nil, timeout_source: "default"
    )
  end

  before do
    run.step.update!(kind: "implement")
    Current.operational_log_indexing_enabled = true
    Observability::EventSink.clear!(kind: :operational)
  end

  after do
    Observability::EventSink.clear!(kind: :operational)
    Current.reset
  end

  def question_events
    Observability::EventSink.flush!(kinds: [ :operational ])
    OperationalLogEvent.where(source: "agent_questions", run_id: run.id)
  end

  it "records eligibility with the resolved policy when implementation starts" do
    messages = []

    described_class.started(run:, resolution:, log: ->(message) { messages << message })

    expect(messages).to include(a_string_including("eligible=true asked=false", "eagerness=balanced"))
    expect(question_events).to include(have_attributes(
      message: "eligible implementation Run started",
      context: include("asked_question" => "false", "question_eagerness" => "balanced")
    ))
  end

  it "records adoption and the batched question count" do
    described_class.asked(run:, resolution:, question_count: 2)

    expect(question_events).to include(have_attributes(
      message: "eligible implementation Run asked an operator question",
      context: include("asked_question" => "true", "question_count" => "2")
    ))
  end
end
