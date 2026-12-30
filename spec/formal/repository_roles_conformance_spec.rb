require "rails_helper"

RSpec.describe "RepositoryRoles model conformance" do
  cases = FormalConformance.cases("repository_roles")

  it "exhausts direct role, best team role, and global-admin combinations" do
    roles = %w[none read write admin]
    expect_input_coverage(cases, flags: %w[global_admin], direct_role: roles, team_role: roles)
  end

  cases.each_with_index do |example, case_index|
    it "matches every Ruby predicate and SQL scope for fixture case #{case_index}" do
      owner = Factories.user
      user = Factories.user(admin: example.fetch("global_admin"))
      repository = Factories.repository(user: owner)
      direct_role = example.fetch("direct_role")
      team_role = example.fetch("team_role")
      repository.repository_memberships.create!(user:, role: direct_role) unless direct_role == "none"
      unless team_role == "none"
        team = Team.create!(name: "Role fixture #{case_index}")
        team.team_memberships.create!(user:, role: "member")
        team.team_repositories.create!(repository:, role: team_role)
      end

      expect(repository.effective_role_for(user) || "none").to eq(example.fetch("effective_role"))
      %w[read write admin].each do |tier|
        expect(repository.member_at_least?(user, tier)).to eq(example.fetch("member_#{tier}"))
      end
      expect(Repository.accessible_repository_ids_for(user).exists?(repository.id)).to eq(example.fetch("accessible"))
      expect(Repository.writable_by(user).exists?(repository.id)).to eq(example.fetch("writable"))
      expect(RepositoryPolicy::Scope.new(user, Repository.all).resolve.exists?(repository.id)).to eq(example.fetch("policy_scope"))
    end
  end
end
