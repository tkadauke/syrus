require "rails_helper"

# Conformance for RepositoryAccess.lean. The design_docs plugin relies on this
# core model rather than mirroring core methods from its deletable package.
RSpec.describe "Repository access model conformance" do
  cases = FormalConformance.cases("repository_access")

  it "matches the core relation and its host facade" do
    expect_input_coverage(cases, flags: %w[direct_membership team_membership user_present])

    cases.each_with_index do |example, index|
      owner = Factories.user(email_address: "repository-access-owner-#{index}@example.com")
      actor = if example.fetch("user_present")
        Factories.user(email_address: "repository-access-actor-#{index}@example.com")
      end
      repository = Factories.repository(user: owner, owner: "formal-access", name: "repository-#{index}")

      if actor && example.fetch("direct_membership")
        repository.repository_memberships.create!(user: actor, role: "read")
      end
      if actor && example.fetch("team_membership")
        team = Team.create!(name: "Repository access team #{index}")
        team.team_memberships.create!(user: actor, role: "member")
        team.team_repositories.create!(repository: repository, role: "read")
      end

      relation_access = Repository.accessible_repository_ids_for(actor).exists?(id: repository.id)
      facade_access = Syrus::Host::RepositoryRecord.accessible_to(actor).any? { |record| record.id == repository.id }

      expect(relation_access).to eq(example.fetch("accessible")), "relation case #{example.inspect}"
      expect(facade_access).to eq(example.fetch("accessible")), "facade case #{example.inspect}"
    end
  end
end
