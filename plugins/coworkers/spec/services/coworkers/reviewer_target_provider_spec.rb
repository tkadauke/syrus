require "rails_helper"

RSpec.describe Coworkers::ReviewerTargetProvider do
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner) }
  let_it_be(:workspace_repository) { Factories.repository(user: owner) }

  def coworker(name:, state: "active")
    Coworkers::Coworker.create!(owner_user: owner, name: name, handle: name.downcase,
      state: state, workspace_repo: workspace_repository.remote_url)
  end

  it "resolves only active owner-local coworkers authorized for the repository" do
    authorized = coworker(name: "Maya")
    authorized.permission_rules.update!(capability: "code.read", approval_policy: "auto", scope: [ repository.id ], actor: owner)
    paused = coworker(name: "Paused", state: "paused")
    paused.permission_rules.update!(capability: "code.read", approval_policy: "auto", scope: [ repository.id ], actor: owner)
    unauthorized = coworker(name: "Outside")

    expect(described_class.options(user: owner, repository: repository)).to contain_exactly(
      include(type: "coworker", reference: authorized.id.to_s, display: include("name" => "Maya"))
    )
    expect { described_class.resolve(reference: paused.id, owner: owner, repository: repository) }
      .to raise_error(ActiveRecord::RecordNotFound)
    expect { described_class.resolve(reference: unauthorized.id, owner: owner, repository: repository) }
      .to raise_error(ActiveRecord::RecordNotFound)
  end

  it "does not read every coworker's rules to resolve one pinned reviewer or to list options" do
    authorized = coworker(name: "Maya")
    authorized.permission_rules.update!(capability: "code.read", approval_policy: "auto", scope: [ repository.id ], actor: owner)

    resolve_queries = count_queries { described_class.resolve(reference: authorized.id, owner: owner, repository: repository) }
    5.times { |index| coworker(name: "Extra#{index}") }
    expect(count_queries { described_class.resolve(reference: authorized.id, owner: owner, repository: repository) }).to eq(resolve_queries)

    few = count_queries { described_class.options(user: owner, repository: repository) }
    5.times { |index| coworker(name: "More#{index}") }
    expect(count_queries { described_class.options(user: owner, repository: repository) }).to eq(few)
  end

  # Counts reads of the permission rules table, the per-coworker cost under test.
  def count_queries(&)
    count = 0
    counter = ->(*, payload) { count += 1 if payload[:sql].match?(/FROM "permission_rules"/) && !payload[:cached] }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record", &)
    count
  end
end
