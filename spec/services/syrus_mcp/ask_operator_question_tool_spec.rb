require "rails_helper"

RSpec.describe Mcp::Tools::AskOperatorQuestionTool do
  let(:run) { Factories.job.initial_run }

  it "records a normalized multi-question batch with defaults" do
    run.step.update!(kind: "implement")
    allow(OperationalLogging).to receive(:ingest)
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
    expect(OperationalLogging).to have_received(:ingest).with(
      hash_including(
        source: "agent_questions",
        message: "eligible implementation Run asked an operator question",
        context: hash_including(
          run_id: run.id, question_eagerness: "balanced",
          question_eagerness_source: "default", asked_question: true,
          question_count: 2
        )
      )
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
    allow(OperationalLogging).to receive(:ingest)

    response = described_class.call(
      questions: [ { question: "Which path?" } ], defaults: [ "Careful" ], server_context: { run: run }
    )

    expect(response).not_to be_error
    expect(OperationalLogging).not_to have_received(:ingest)
  end
end
