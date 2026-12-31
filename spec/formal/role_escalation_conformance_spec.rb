require "rails_helper"

RSpec.describe "RoleEscalation model conformance", type: :request do
  cases = FormalConformance.cases("role_escalation")

  it "exhausts changed roles, authority facts, and real mutation surfaces" do
    roles = %w[none read write admin]
    expect_input_coverage(cases, flags: %w[repository_admin team_owner], before_role: roles, requested_role: roles,
      surface: %w[direct_membership team_membership team_grant]) do |input|
      input.fetch("before_role") != input.fetch("requested_role")
    end

    cases.each_with_index do |example, index|
      owner = Factories.user(email_address: "role-owner-#{index}@example.com")
      actor = Factories.user(email_address: "role-actor-#{index}@example.com")
      target = Factories.user(email_address: "role-target-#{index}@example.com")
      repository = Factories.repository(user: owner, owner: "role-fixture-#{index}", name: "repo")
      team = Team.create!(name: "Role escalation fixture #{index}")

      repository.repository_memberships.create!(user: actor, role: "admin") if example.fetch("repository_admin")
      if example.fetch("surface") == "team_membership"
        team.team_memberships.create!(user: actor, role: example.fetch("team_owner") ? "owner" : "member")
      elsif example.fetch("team_owner")
        authority_team = Team.create!(name: "Unrelated authority fixture #{index}")
        authority_team.team_memberships.create!(user: actor, role: "owner")
      end
      sign_in_as(actor)

      mutate_surface(example, repository:, team:, target:)

      if example.fetch("accepted")
        expect(response.status).to be_between(200, 299), "fixture case #{index}: #{example.inspect}"
      else
        expect(response.status).not_to be_between(200, 299), "fixture case #{index}: #{example.inspect}"
      end
      expect(repository.reload.effective_role_for(target) || "none")
        .to eq(example.fetch("effective_role_after")), "fixture case #{index}"
    end
  end

  def mutate_surface(example, repository:, team:, target:)
    before = example.fetch("before_role")
    requested = example.fetch("requested_role")

    case example.fetch("surface")
    when "direct_membership"
      membership = repository.repository_memberships.create!(user: target, role: before) unless before == "none"
      request_membership_change(repository, target, membership, requested)
    when "team_grant"
      team.team_memberships.create!(user: target, role: "member")
      grant = team.team_repositories.create!(repository:, role: before) unless before == "none"
      request_grant_change(repository, team, grant, requested)
    when "team_membership"
      team.team_repositories.create!(repository:, role: requested) unless requested == "none"
      membership = team.team_memberships.create!(user: target, role: "member") unless before == "none"
      request_team_membership_change(team, target, membership, requested)
    end
  end

  def request_membership_change(repository, target, membership, requested)
    if membership.nil?
      post "/api/v1/app/repositories/#{repository.id}/memberships",
        params: { email: target.email_address, role: requested }, as: :json
    elsif requested == "none"
      delete "/api/v1/app/repositories/#{repository.id}/memberships/#{membership.id}"
    else
      patch "/api/v1/app/repositories/#{repository.id}/memberships/#{membership.id}",
        params: { role: requested }, as: :json
    end
  end

  def request_grant_change(repository, team, grant, requested)
    if grant.nil?
      post "/api/v1/app/repositories/#{repository.id}/team_grants",
        params: { team_name: team.name, role: requested }, as: :json
    elsif requested == "none"
      delete "/api/v1/app/repositories/#{repository.id}/team_grants/#{grant.id}"
    else
      patch "/api/v1/app/repositories/#{repository.id}/team_grants/#{grant.id}",
        params: { role: requested }, as: :json
    end
  end

  def request_team_membership_change(team, target, membership, requested)
    if membership.nil?
      post "/api/v1/app/teams/#{team.id}/memberships",
        params: { email: target.email_address, role: "member" }, as: :json
    elsif requested == "none"
      delete "/api/v1/app/teams/#{team.id}/memberships/#{membership.id}"
    else
      patch "/api/v1/app/teams/#{team.id}/memberships/#{membership.id}",
        params: { role: "owner" }, as: :json
    end
  end
end
