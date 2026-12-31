require "rails_helper"

RSpec.describe PendingActions::EmergencyLand do
  include ActiveJob::TestHelper
  let_it_be(:bootstrap_admin) { Factories.user(admin: true) }
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner) }
  let_it_be(:chat_session) { ChatSession.create!(user: owner, repository: repository, mode: "coding") }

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

  it "requires repository context for a direct checkout submission" do
    expect {
      chat_session.pending_actions.create!(action: "emergency_land",
        payload: { "title" => "Incident fix", "description" => "Restore service", "head_sha" => "a" * 40 }, requested_by: "agent")
    }.to raise_error(ActiveRecord::RecordInvalid) { |error| expect(error.record.errors[:payload]).to be_present }
  end
end
