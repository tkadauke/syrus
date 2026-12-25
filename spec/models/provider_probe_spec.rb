require "rails_helper"

RSpec.describe ProviderProbe do
  let(:user) { Factories.user }
  let(:probe) { described_class.request!(provider: "claude", worker_os: "linux", requested_by: user) }

  it "starts queued with a deadline" do
    expect(probe).to have_attributes(status: "queued", result: nil, expires_at: be > Time.current)
  end

  it "validates worker OS, status and result" do
    expect(described_class.new(provider: "claude", worker_os: "beos", requested_by: user)).not_to be_valid
    expect(described_class.new(provider: "claude", worker_os: "linux", requested_by: user, result: "great")).not_to be_valid
  end

  it "is claimed by exactly one starter" do
    expect(probe.start!).to be(true)
    expect(described_class.find(probe.id).start!).to be(false)
  end

  it "keeps its first completion" do
    expect(probe.complete!(result: "passed")).to be(true)
    expect(probe.complete!(result: "timeout")).to be(false)
    expect(probe.reload.result).to eq("passed")
  end

  it "expires only while unfinished and past its deadline" do
    probe.expire_if_overdue!
    expect(probe.reload.status).to eq("queued")

    probe.update_columns(expires_at: 1.second.ago)
    probe.expire_if_overdue!
    expect(probe.reload).to have_attributes(status: "completed", result: "timeout")
  end
end
