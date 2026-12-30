require "rails_helper"

RSpec.describe Steps::RefreshJobMetadata do
  def feedback_for(trigger_kind:, artifacts: {})
    job = Factories.job_with_run(workflow_attrs: { trigger_kind: trigger_kind, artifacts: artifacts.stringify_keys },
                                 step_attrs: { kind: "refresh_job_metadata" },
                                 run_attrs: { state: "running", agent_diff: "diff" })
    run = job.runs.sole
    handler = described_class.new(run)
    allow(handler).to receive(:workspace).and_return(prepared_step_workspace(run.step.workflow))
    allow(handler).to receive(:run_agent) { run.step.workflow.set_artifact!("job_metadata", { "changed" => false }) }
    handler.call

    feedback = Workflow::FeedbackKind.for(run.step.workflow)&.plain_text
    expect(run.reload.prompt).to include(feedback.presence || "(none recorded)")
    feedback
  end

  describe "feedback supplied to the metadata agent" do
    context "when trigger_kind is pr_comment" do
      it "joins pr_comments bodies with double newlines" do
        comments = [
          { "body" => "Please add tests." },
          { "body" => "Also fix the typo." }
        ]
        feedback = feedback_for(trigger_kind: "pr_comment", artifacts: { pr_comments: comments })

        expect(feedback).to eq("Please add tests.\n\nAlso fix the typo.")
      end

      it "skips blank comment bodies" do
        comments = [{ "body" => "" }, { "body" => "Non-blank." }]
        feedback = feedback_for(trigger_kind: "pr_comment", artifacts: { pr_comments: comments })

        expect(feedback).to eq("Non-blank.")
      end

      it "returns empty string when no pr_comments artifact" do
        feedback = feedback_for(trigger_kind: "pr_comment")
        expect(feedback).to eq("")
      end
    end

    context "when trigger_kind is chat_feedback" do
      it "returns the chat_feedback artifact as a string" do
        feedback = feedback_for(trigger_kind: "chat_feedback", artifacts: { chat_feedback: "Please refactor the helper." })
        expect(feedback).to eq("Please refactor the helper.")
      end

      it "returns empty string when no chat_feedback artifact" do
        feedback = feedback_for(trigger_kind: "chat_feedback")
        expect(feedback).to eq("")
      end
    end

    context "when trigger_kind has no feedback kind (e.g. ci_failure)" do
      it "returns nil" do
        feedback = feedback_for(trigger_kind: "ci_failure")
        expect(feedback).to be_nil
      end
    end
  end
end
