require "rails_helper"

RSpec.describe Coworkers::PushGuard do
  let(:owner) { Factories.user }
  let(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya",
      workspace_repo: Factories.repository(user: owner).remote_url)
  end
  subject(:guard) { described_class.new(coworker:) }

  it "allows only the coworker's home, chat, run, and archive refs" do
    expect(guard.allow!("coworkers/maya")).to eq("coworkers/maya")
    expect(guard.allow!("refs/heads/coworkers/chat/#{coworker.id}-42")).to eq("coworkers/chat/#{coworker.id}-42")
    expect(guard.allow!("refs/heads/coworkers/run/#{coworker.id}-42")).to eq("coworkers/run/#{coworker.id}-42")
    expect(guard.allow!("coworkers/archived/maya-2026-10-29-2")).to eq("coworkers/archived/maya-2026-10-29-2")
  end

  it "rejects a foreign ref" do
    expect { guard.allow!("coworkers/ada") }.to raise_error(described_class::ForeignRef)
    expect { guard.allow!("main") }.to raise_error(described_class::ForeignRef)
    expect { guard.allow!("coworkers/run/#{coworker.id + 1}-42") }.to raise_error(described_class::ForeignRef)
    expect { guard.allow!("coworkers/chat/#{coworker.id + 1}-42") }.to raise_error(described_class::ForeignRef)
  end

  it "allows only this coworker's recovery refs" do
    expect(guard.allow_recovery!("coworker-recovery/#{coworker.id}-20261110-ab12/attempt")).to eq("coworker-recovery/#{coworker.id}-20261110-ab12/attempt")
    expect(guard.allow_recovery!("refs/heads/coworker-recovery/#{coworker.id}-x/home")).to eq("coworker-recovery/#{coworker.id}-x/home")
    expect { guard.allow_recovery!("coworker-recovery/#{coworker.id + 1}-x/home") }.to raise_error(described_class::ForeignRef)
    expect { guard.allow_recovery!("coworker-recovery/#{coworker.id}-x/other") }.to raise_error(described_class::ForeignRef)
    expect { guard.allow_recovery!("coworkers/maya") }.to raise_error(described_class::ForeignRef)
  end
end
