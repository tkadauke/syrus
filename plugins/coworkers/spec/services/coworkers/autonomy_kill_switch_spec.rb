require "rails_helper"

RSpec.describe Coworkers::AutonomyKillSwitch do
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner) }
  let_it_be(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-autonomy-kill", workspace_repo: repository.remote_url)
  end

  it "revokes all five autonomy capabilities but leaves unrelated authority" do
    Coworkers::JobAutonomy::CAPABILITIES.each_value do |capability|
      coworker.permission_rules.update!(capability:, approval_policy: "auto", scope: repository.id,
        constraints: { "mode" => "enabled" }, actor: owner)
    end
    coworker.permission_rules.update!(capability: "code.read", approval_policy: "auto", scope: repository.id, actor: owner)

    expect(described_class.call(coworker:, actor: owner)).to eq(5)

    active = coworker.permission_rules.rules.pluck(:capability).map { |value| value.sub(/@v\d+\z/, "") }
    expect(active & Coworkers::JobAutonomy::CAPABILITIES.values).to be_empty
    expect(active).to include("code.read")
    expect(Permissions::CoworkerAudit.events_for(coworker).last.action).to eq("coworker_job_autonomy_disabled")
  end
end
