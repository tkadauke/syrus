require "rails_helper"

RSpec.describe Coworkers::BackgroundRunDestination do
  let(:owner) { Factories.user }
  let(:repository) { Factories.repository(user: owner) }
  let(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-destination",
      workspace_repo: repository.remote_url)
  end
  let(:chat) { ChatSession.create!(user: owner, repository:, title: "Maya side") }
  let!(:link) { Coworkers::Chat.create!(coworker:, chat_session: chat, role: "side") }
  let(:job) do
    Job.create!(user: owner, repository:, kind: "coworker_task", priority: "low", origin: "coworkers",
      origin_id: coworker.id.to_s, issue_title: "One off", issue_body: "Do it")
  end
  let(:workflow) do
    Coworkers::Workflow.instantiate(job:, artifacts: { described_class::ARTIFACT => chat.id })
  end

  before { PluginRecord.find_or_create_by!(name: "coworkers").update!(enabled: true, disableable: true) }

  it "accepts an active linked chat at launch and delivery time" do
    expect(described_class.for_launch!(chat)).to eq(chat)
    expect(described_class.for_workflow!(workflow)).to eq(chat)
  end

  it "rejects an archived destination at launch and records the delivery failure" do
    chat.chat_participants.find_by!(user_id: owner.id).update!(hidden_at: Time.current)

    expect { described_class.for_launch!(chat) }.to raise_error(described_class::Invalid, /archived/)
    expect { described_class.for_workflow!(workflow) }.to raise_error(described_class::Invalid, /archived/)
    expect(workflow.reload.artifact("coworker_delivery_error")).to eq("the destination chat is archived")
  end

  it "rejects an inactive coworker at launch and delivery time" do
    coworker.update!(state: "paused")

    expect { described_class.for_launch!(chat) }.to raise_error(described_class::Invalid, /not active/)
    expect { described_class.for_workflow!(workflow) }.to raise_error(described_class::Invalid, /not active/)
    expect(workflow.reload.artifact("coworker_delivery_error")).to eq("the destination coworker is not active")
  end

  it "rejects a workflow whose Job belongs to another coworker" do
    workflow
    job.update_columns(origin_id: "#{coworker.id + 1}")

    expect { described_class.for_workflow!(workflow) }
      .to raise_error(described_class::Invalid, /another coworker/)
    expect(workflow.reload.artifact("coworker_delivery_error")).to eq("the recorded destination belongs to another coworker")
  end

  it "rejects a workflow whose Job belongs to another owner" do
    job.update_columns(user_id: Factories.user.id)

    expect { described_class.for_workflow!(workflow) }
      .to raise_error(described_class::Invalid, /another owner/)
    expect(workflow.reload.artifact("coworker_delivery_error")).to eq("the recorded destination belongs to another owner")
  end
end
