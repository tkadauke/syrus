require "rails_helper"

RSpec.describe Mcp::Tools::AskOperatorQuestionTool do
  let_it_be(:run) { Factories.job.initial_run }

  it "asks for enough context to answer each item in isolation" do
    expect(described_class.description.squish).to include(
      "including later items in a batch", "application or system and the feature",
      "what someone is doing", "what happens today", "why the answer matters",
      "everyday language", "one concrete decision", "visible question",
      "recommend and why", "match the separate default",
      "what people will experience", "meaningful tradeoffs"
    )
  end

  it "tells workers to offer only options the Run can execute immediately" do
    description = described_class.description
    expect(description).to include("executable by this Run immediately")
    expect(description).to include("wait for an external event")
    expect(description).to include("re-run")
    expect(description).to include("operator-gated Job")

    prompt = QuestionEagerness::Base.for("balanced").prompt
    expect(prompt).to include("Never offer an option that says you will stop and wait")
    expect(prompt).to include("operator re-runs the Job once X lands")
    expect(prompt).to include("depends_on_job_ids")
  end

  def adoption_events
    Observability::EventSink.flush!(kinds: [ :operational ])
    OperationalLogEvent.where(source: "agent_questions", run_id: run.id)
  end

  it "records a normalized multi-question batch with defaults" do
    run.step.update!(kind: "implement")
    allow(OperationalLogging).to receive(:enabled_for_instance?).and_return(true)
    response = described_class.call(
      questions: [
        { question: "Which path?", options: [ "Fast", "Careful" ] },
        { question: "Any constraints?" }
      ],
      defaults: [ "Careful", "No additional constraints" ],
      server_context: { run: run }
    )

    expect(response).not_to be_error
    expect(run.agent_questions.sole).to have_attributes(
      questions: [
        { "question" => "Which path?", "options" => [ "Fast", "Careful" ], "multiple" => false },
        { "question" => "Any constraints?", "options" => nil, "multiple" => false }
      ],
      defaults: [ "Careful", "No additional constraints" ]
    )
    expect(adoption_events.sole.context).to include(
      "question_eagerness" => "balanced", "question_eagerness_source" => "default",
      "asked_question" => "true", "question_count" => "2"
    )
  end

  it "rejects a missing default" do
    response = described_class.call(
      questions: [ { question: "Which path?" } ], defaults: [], server_context: { run: run }
    )

    expect(response).to be_error
    expect(run.agent_questions).to be_empty
  end

  it "does not emit implementation adoption telemetry for another step handler" do
    run.step.update!(kind: "respond")
    allow(OperationalLogging).to receive(:enabled_for_instance?).and_return(true)

    response = described_class.call(
      questions: [ { question: "Which path?" } ], defaults: [ "Careful" ], server_context: { run: run }
    )

    expect(response).not_to be_error
    expect(adoption_events).to be_empty
  end
end
