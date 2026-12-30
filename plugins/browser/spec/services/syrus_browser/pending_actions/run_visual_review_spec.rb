require "rails_helper"

RSpec.describe PendingActions::RunVisualReview do
  include ActiveJob::TestHelper

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def stub_visual_review_plan(enabled:)
    enabled ? stub_workflow_judge(step_kind: "visual_review") : stub_no_workflow_judges
  end

  def pending_action(job)
    chat_session.pending_actions.create!(
      action: "run_visual_review",
      payload: { "job_id" => job.id },
      requested_by: "agent"
    )
  end

  it "dispatches a manual_visual_review workflow and stores it as the result" do
    stub_visual_review_plan(enabled: true)
    job = Factories.job_record(user: user, repository: repository, state: "implemented")
    action = pending_action(job)

    action.confirm!(user: user)

    expect(action.reload).to be_confirmed
    expect(action.result).to be_a(Workflow)
    expect(action.result.trigger_kind).to eq("manual_visual_review")
  end

  it "carries instructions through confirmation and exposes them in operator output" do
    stub_visual_review_plan(enabled: true)
    job = Factories.job_record(user: user, repository: repository, state: "implemented")
    action = chat_session.pending_actions.create!(
      action: "run_visual_review",
      payload: { "job_id" => job.id, "prompt" => "Capture the sticky header boundary." },
      requested_by: "agent"
    )

    action.confirm!(user: user)

    expect(action.reload.result.artifact("manual_visual_review_instructions")).to eq("Capture the sticky header boundary.")
    expect(described_class.new(action).action_detail).to include("instructions: Capture the sticky header boundary.")
    expect(described_class.new(action).tool_card_outcome).to include(instructions: "Capture the sticky header boundary.")
  end

  it "rejects blank or oversized instructions in a forged pending payload" do
    job = Factories.job_record(user: user, repository: repository, state: "implemented")

    [ " ", "x" * 4_001 ].each do |prompt|
      expect {
        chat_session.pending_actions.create!(
          action: "run_visual_review",
          payload: { "job_id" => job.id, "prompt" => prompt },
          requested_by: "agent"
        )
      }.to raise_error(ActiveRecord::RecordInvalid)
    end
  end

  it "presents screenshots added to the resulting workflow after confirmation" do
    stub_visual_review_plan(enabled: true)
    job = Factories.job_record(user: user, repository: repository, state: "implemented")
    action = pending_action(job)
    action.confirm!(user: user)
    workflow = action.reload.result
    workflow.set_artifact!("typed_artifacts", [
      {
        "type" => "visual_review_screenshot_run_1_1",
        "title" => "Desktop result",
        "renderer_type" => "image_diff",
        "payload" => {
          "image_url" => "/api/v1/app/workflows/#{workflow.id}/visual_artifact?type=visual_review_screenshot_run_1_1",
          "content_type" => "image/png",
          "byte_size" => 1234,
          "viewport" => { "width" => 1440, "height" => 900 },
          "text" => "must not be exposed"
        }
      },
      {
        "type" => "structured_report",
        "title" => "Not an image",
        "renderer_type" => "json",
        "payload" => { "content_type" => "application/json", "image_url" => "/not-an-image" }
      }
    ])

    expect(described_class.new(action.reload).tool_card_outcome).to eq(
      workflow_id: workflow.id,
      job_id: job.id,
      media: [
        {
          type: "visual_review_screenshot_run_1_1",
          title: "Desktop result",
          image_url: "/api/v1/app/workflows/#{workflow.id}/visual_artifact?type=visual_review_screenshot_run_1_1",
          content_type: "image/png",
          byte_size: 1234,
          viewport: { "width" => 1440, "height" => 900 }
        }
      ]
    )
  end

  it "raises ArgumentError when the job is not runnable" do
    stub_visual_review_plan(enabled: true)
    job = Factories.job_record(user: user, repository: repository, state: "running")
    action = pending_action(job)

    expect { action.confirm!(user: user) }.to raise_error(ArgumentError)
    expect(job.workflows.where(trigger_kind: "manual_visual_review")).to be_empty
  end

  it "raises ArgumentError when visual review is not configured" do
    stub_visual_review_plan(enabled: false)
    job = Factories.job_record(user: user, repository: repository, state: "implemented")
    action = pending_action(job)

    expect { action.confirm!(user: user) }.to raise_error(ArgumentError)
    expect(job.workflows.where(trigger_kind: "manual_visual_review")).to be_empty
  end

  it "raises RecordNotFound when the job belongs to another user" do
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user)
    other_job = Factories.job_record(user: other_user, repository: other_repo, state: "implemented")
    action = chat_session.pending_actions.create!(
      action: "run_visual_review",
      payload: { "job_id" => other_job.id },
      requested_by: "agent"
    )

    expect { action.confirm!(user: user) }.to raise_error(ActiveRecord::RecordNotFound)
  end
end
