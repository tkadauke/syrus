require "rails_helper"

# Conformance for MembershipSafety: both callers meet at :before_parent_lock,
# then the mutex stands in for the parent row lock which SQLite test databases
# cannot demonstrate. Everything inside that boundary is the real model method:
# locked reload, protected-role count, guard, and update or destroy.
RSpec.describe "MembershipSafety model conformance", :ci_only do
  self.use_transactional_tests = false

  OPERATIONS = {
    demote: ->(membership, lower_role, _destroy_method) { membership.update_role!(lower_role) },
    remove: ->(membership, _lower_role, destroy_method) { membership.public_send(destroy_method) }
  }.freeze

  def exercise_pair(parent_class:, parent_factory:, memberships_factory:, membership_class:, lower_role:, count:,
    error_class:, destroy_method:, operations:)
    parent = parent_factory.call
    memberships = memberships_factory.call(parent)
    mutex = Mutex.new
    barrier = nil

    allow_any_instance_of(parent_class).to receive(:with_lock) do |_record, &block|
      barrier.wait(:before_parent_lock)
      mutex.synchronize(&block)
    end

    writers = memberships.zip(operations).map do |membership, operation_name|
      lambda do |writer_barrier|
        barrier = writer_barrier
        current = membership_class.find(membership.id)
        OPERATIONS.fetch(operation_name).call(current, lower_role, destroy_method)
      rescue error_class
        nil
      end
    end

    cleanup = lambda do
      parent_class.find_by(id: parent.id)&.destroy!
      memberships.each { |membership| complete_memory_offboarding!(membership.user) if membership.user }
    end
    run_concurrent_writers(writers, cleanup:) do
      expect(count.call(parent_class.find(parent.id))).to eq(1)
    end
  end

  OPERATIONS.keys.product(OPERATIONS.keys).each do |operations|
    it "preserves one repository admin across concurrent #{operations.join(' and ')}" do
      exercise_pair(
        parent_class: Repository,
        parent_factory: -> { Factories.repository(user: Factories.user) },
        memberships_factory: lambda do |repository|
          [
            repository.repository_memberships.first,
            repository.repository_memberships.create!(user: Factories.user, role: "admin")
          ]
        end,
        membership_class: RepositoryMembership,
        lower_role: "write",
        count: ->(repository) { repository.repository_memberships.at_least("admin").count },
        error_class: RepositoryMembership::LastAdminError,
        destroy_method: :destroy_preserving_admin!,
        operations:
      )
    end

    it "preserves one team owner across concurrent #{operations.join(' and ')}" do
      exercise_pair(
        parent_class: Team,
        parent_factory: -> { Team.create!(name: "Concurrent safety") },
        memberships_factory: lambda do |team|
          [
            team.team_memberships.create!(user: Factories.user, role: "owner"),
            team.team_memberships.create!(user: Factories.user, role: "owner")
          ]
        end,
        membership_class: TeamMembership,
        lower_role: "member",
        count: ->(team) { team.team_memberships.where(role: "owner").count },
        error_class: TeamMembership::LastOwnerError,
        destroy_method: :destroy_preserving_owner!,
        operations:
      )
    end
  end

  it "matches every non-dangerous repository update and removal branch" do
    repository = Factories.repository(user: Factories.user)
    membership = repository.repository_memberships.create!(user: Factories.user, role: "read")
    users = repository.repository_memberships.map(&:user)

    membership.update_role!("write")
    membership.update_role!("admin")
    membership.update_role!("admin")
    membership.update_role!("read")
    membership.destroy_preserving_admin!

    expect(repository.repository_memberships.at_least("admin").count).to eq(1)
  ensure
    repository&.destroy!
    Array(users).each { |user| complete_memory_offboarding!(user) }
  end

  it "matches every non-dangerous team update and removal branch" do
    team = Team.create!(name: "Branch coverage")
    team.team_memberships.create!(user: Factories.user, role: "owner")
    membership = team.team_memberships.create!(user: Factories.user, role: "member")
    users = team.team_memberships.map(&:user)

    membership.update_role!("member")
    membership.update_role!("owner")
    membership.update_role!("owner")
    membership.update_role!("member")
    membership.destroy_preserving_owner!

    expect(team.team_memberships.where(role: "owner").count).to eq(1)
  ensure
    team&.destroy!
    Array(users).each { |user| complete_memory_offboarding!(user) }
  end
end
