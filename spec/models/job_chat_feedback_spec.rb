require "rails_helper"

RSpec.describe JobChatFeedback do
  it "carries pending feedback onto a recovery workflow and applies it on success" do
    job = Factories.job_record(state: "failed")
    feedback = described_class.create!(job: job, feedback: "Keep the requested fallback.", status: "pending")

    workflow = WorkUnits::Launcher.instantiate(kind: "retry", job: job)

    expect(workflow.artifact("chat_feedback")).to eq("Keep the requested fallback.")
    expect(workflow.artifact("job_chat_feedback_ids")).to eq([ feedback.id ])
    expect(feedback.reload.workflow).to eq(workflow)

    workflow.steps.where(kind: %w[implement respond]).first.update!(state: "succeeded")
    workflow.update!(state: "succeeded")
    Workflows::LifecyclePropagation.new(workflow).succeeded!
    expect(feedback.reload).to be_applied
  end
end
