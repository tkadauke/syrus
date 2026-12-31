require "rails_helper"

RSpec.describe "LandingLaneRecipients model conformance", :app_events do
  cases = FormalConformance.cases("landing_lane_recipients")

  it "exhausts direct role, best team role, and global-admin combinations" do
    roles = %w[none read write admin]
    expect_input_coverage(cases, flags: %w[global_admin], direct_role: roles, team_role: roles)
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

      job = Factories.job_record(user: owner, repository:)
      recipients = []
      allow(AppUserChannel).to receive(:broadcast_to).and_wrap_original do |original, recipient, event|
        recipients << recipient if event["type"] == "landing_lanes.updated" && event["id"] == repository.id
        original.call(recipient, event)
      end
      job.workflows.create!(trigger_kind: "auto_merge")
      visible = RepositoryPolicy::Scope.new(user, Repository.all).resolve.exists?(repository.id)

      expect(recipients).to include(owner)
      expect(recipients.include?(user)).to eq(example.fetch("recipient"))
      expect(visible).to eq(example.fetch("policy_scope"))
      expect(recipients.include?(user)).to eq(visible)
    end
  end
end
