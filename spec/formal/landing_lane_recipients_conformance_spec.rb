require "rails_helper"

RSpec.describe "LandingLaneRecipients model conformance" do
  cases = FormalConformance.cases("landing_lane_recipients")

  it "exhausts direct role, best team role, and global-admin combinations" do
    expect(cases.size).to eq(32)
  end

  cases.each_with_index do |example, case_index|
    it "matches both Ruby recipient scopes for fixture case #{case_index}" do
      owner = Factories.user
      user = Factories.user(admin: example.fetch("global_admin"))
      repository = Factories.repository(user: owner)
      direct_role = example.fetch("direct_role")
      team_role = example.fetch("team_role")
      repository.repository_memberships.create!(user:, role: direct_role) unless direct_role == "none"
      unless team_role == "none"
        team = Team.create!(name: "Landing lane fixture #{case_index}")
        team.team_memberships.create!(user:, role: "member")
        team.team_repositories.create!(repository:, role: team_role)
      end

      recipients = Workflow.allocate.send(:landing_lane_recipients, repository.id)
      policy_scope = RepositoryPolicy::Scope.new(user, Repository.all).resolve

      expect(recipients.exists?(user.id)).to eq(example.fetch("recipient"))
      expect(policy_scope.exists?(repository.id)).to eq(example.fetch("policy_scope"))
      expect(recipients.exists?(user.id)).to eq(policy_scope.exists?(repository.id))
    end
  end
end
