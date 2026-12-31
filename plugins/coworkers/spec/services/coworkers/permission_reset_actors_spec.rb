require "rails_helper"

RSpec.describe Coworkers::PermissionResetActors do
  it "finds a coworker by handle or name and returns its GlobalID" do
    owner = Factories.user
    repository = Factories.repository(user: owner)
    actor = Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya_qa", workspace_repo: repository.remote_url)

    [ "@maya_q", "May" ].each do |query|
      expect(described_class.permission_reset_actors(query:, limit: 10))
        .to include(id: actor.to_global_id.to_s, label: "Maya (@maya_qa)")
    end
  end
end
