require "rails_helper"

RSpec.describe TeamMembership do
  let_it_be(:team) { Team.create!(name: "Platform") }
  let_it_be(:user) { Factories.user }

  it "locks the destination team when adding a grant" do
    team
    expect(Team).to receive(:lock).and_call_original

    team.team_memberships.create!(user: user, role: "member")
  end

  it "accepts a valid role" do
    membership = team.team_memberships.build(user: user, role: "member")
    expect(membership).to be_valid
  end

  it "rejects an unknown role" do
    membership = team.team_memberships.build(user: user, role: "admin")
    expect(membership).not_to be_valid
    expect(membership.errors[:role]).to be_present
  end

  it "rejects a duplicate membership for the same user" do
    team.team_memberships.create!(user: user, role: "member")
    duplicate = team.team_memberships.build(user: user, role: "owner")

    expect(duplicate).not_to be_valid
    expect(duplicate.errors[:user_id]).to be_present
  end

  it "allows the same user on two different teams" do
    other_team = Team.create!(name: "Growth")
    team.team_memberships.create!(user: user, role: "member")
    membership = other_team.team_memberships.build(user: user, role: "member")

    expect(membership).to be_valid
  end

  it "invalidates dashboard chrome for the affected user after permission changes" do
    membership = team.team_memberships.create!(user: user, role: "member")
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    other = Factories.user
    other_revision = App::DashboardChromeCache.revision_for(other)

    expect { membership.update!(role: "owner") }.to change { App::DashboardChromeCache.revision_for(user) }
    expect(App::DashboardChromeCache.revision_for(other)).to eq(other_revision)
  end

  describe "protected owner mutations" do
    it "serializes concurrent demotions so at least one owner remains" do
      first_owner = team.team_memberships.create!(user: user, role: "owner")
      second_owner = team.team_memberships.create!(user: Factories.user, role: "owner")
      lock = Mutex.new
      allow_any_instance_of(Team).to receive(:with_lock) do |_team, &block|
        lock.synchronize(&block)
      end

      errors = [ first_owner, second_owner ].map do |membership|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            membership.update_role!("member")
            nil
          rescue TeamMembership::LastOwnerError => error
            error
          end
        end
      end.map(&:value)

      expect(errors.compact).to contain_exactly(an_instance_of(TeamMembership::LastOwnerError))
      expect(team.team_memberships.where(role: "owner").count).to eq(1)
    end
  end
end
