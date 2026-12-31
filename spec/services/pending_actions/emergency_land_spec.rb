require "rails_helper"

RSpec.describe PendingActions::EmergencyLand do
  include ActiveJob::TestHelper
  let!(:bootstrap_admin) { Factories.user(admin: true) }
  let(:owner) { Factories.user }
  let(:repository) { Factories.repository(user: owner) }
  let(:chat_session) { ChatSession.create!(user: owner, repository: repository, mode: "coding") }

  before do
    Feature.find_or_create_by!(slug: "emergency_land") { |feature| feature.category = "Labs"; feature.name = "Emergency land" }.update!(enabled: true)
  end

  it "queues confirmed landing on the chat worker" do
    job = Factories.job_record(user: owner, repository: repository, state: "implemented", branch_name: "syrus/incident")
    action = chat_session.pending_actions.create!(action: "emergency_land", payload: {
      "job_id" => job.id, "repository_id" => repository.id, "branch_name" => job.branch_name, "head_sha" => "a" * 40
    }, requested_by: "agent")

    expect { action.confirm!(user: owner) }.to have_enqueued_job(EmergencyLandConfirmJob).with(action.id)
    expect(action.reload).to be_confirming
    expect(action.execution_status).to eq("running")
    expect(PendingActions::EmergencyLand.new(action).presentation_detail).to include("Confirmed head: #{"a" * 40}")
  end

  it "allows a failed capture to be retried but rechecks an intervening break-glass reservation" do
    job = Factories.job_record(user: owner, repository: repository, kind: "direct", state: "failed",
      issue_number: nil, branch_name: "syrus/incident", pr_number: 73, emergency_land_source_sha: "d" * 40)
    action = chat_session.pending_actions.create!(action: "emergency_land", requested_by: "agent", payload: {
      "job_id" => job.id, "repository_id" => repository.id, "branch_name" => job.branch_name,
      "head_sha" => job.emergency_land_source_sha
    })

    attach_work_unit(Workflow.create!(job:, trigger_kind: "break_glass_repair", agent_provider: "claude"))

    expect { PendingActions::EmergencyLand.new(action).revalidate_availability! }
      .to raise_error(PendingActions::PreconditionMoot) { |error| expect(error.reason_code).to eq("active_work_lock") }
  end

  it "requires repository context for a direct checkout submission" do
    expect {
      chat_session.pending_actions.create!(action: "emergency_land",
        payload: { "title" => "Incident fix", "description" => "Restore service", "head_sha" => "a" * 40 }, requested_by: "agent")
    }.to raise_error(ActiveRecord::RecordInvalid) { |error| expect(error.record.errors[:payload]).to be_present }
  end
end
