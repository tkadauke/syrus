require "rails_helper"

# Conformance (formal/ORACLE.md): the fixture covers absent, regular and admin
# actors across every credential scope. Repository cases exercise all direct
# and team grant roles, both with and without team membership. User and team
# cases exercise own/other. Each case calls the real visibility query and the
# real mutation authorization independently.
RSpec.describe "Credential management visibility model conformance" do
  cases = FormalConformance.cases("management_visibility")

  it "shows exactly the credentials the actor may manage" do
    disagreements = cases.filter_map.with_index do |example, index|
      actor = if example.fetch("actor_present")
        Factories.user(
          admin: example.fetch("actor_admin"),
          email_address: "management-model-actor-#{index}@example.com"
        )
      end
      other_user = Factories.user(email_address: "management-model-other-#{index}@example.com")
      repository = Factories.repository(user: other_user, owner: "model-#{index}", name: "repository")
      team = Team.create!(name: "Management model team #{index}")

      if actor
        direct_role = example.fetch("direct_repository_role")
        repository.repository_memberships.create!(user: actor, role: direct_role) unless direct_role == "none"

        if example.fetch("team_member")
          team.team_memberships.create!(
            user: actor,
            role: example.fetch("team_owner") ? "owner" : "member"
          )
        end
        team_role = example.fetch("team_repository_role")
        team.team_repositories.create!(repository:, role: team_role) unless team_role == "none"
      end

      scope_type = example.fetch("scope")
      scope_id = case scope_type
      when "user" then example.fetch("owns_user") && actor ? actor.id : other_user.id
      when "repository" then repository.id
      when "team" then team.id
      end
      credential = CredentialStore::Credential.create!(
        name: "Management model credential #{index}",
        credential_type: "credential_store.generic",
        scope_type:,
        scope_id:,
        created_by: other_user,
        owner_user: other_user,
        payload: "secret"
      )

      authorization = CredentialStore::ManagementAuthorization.new(actor)
      manageable_scope_keys = authorization.manageable_scope_keys
      key_manageable = manageable_scope_keys == :all ||
        manageable_scope_keys.include?(authorization.scope_key(scope_type, scope_id))
      ruby = {
        "visible" => authorization.visible_scope.exists?(id: credential.id),
        "manageable" => authorization.can_manage?(credential)
      }
      model = example.slice("visible", "manageable")
      unless ruby == model && key_manageable == model.fetch("manageable")
        "input #{example.except("visible", "manageable")}: Ruby #{ruby}, " \
          "scope keys manageable #{key_manageable}, model #{model}"
      end
    end

    expect(disagreements).to be_empty, disagreements.join("\n")
  end
end
