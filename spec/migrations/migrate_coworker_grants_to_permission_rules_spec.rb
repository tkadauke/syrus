require "rails_helper"
require Rails.root.join("plugins/coworkers/db/migrate/20261104120818_migrate_coworker_grants_to_permission_rules")

RSpec.describe MigrateCoworkerGrantsToPermissionRules do
  subject(:migration) { described_class.new }

  let(:owner) { Factories.user }
  let(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-migrate",
      workspace_repo: "https://github.com/acme/workspace.git")
  end

  it "reports translation diagnostics without aborting the migration" do
    grant = coworker.grants.create!(capability: "workspace.files", approval_policy: "queue")
    # Simulate a legacy value that current validations no longer accept.
    grant.update_column(:approval_policy, "obsolete")
    diagnostics = []
    allow(migration).to receive(:say) do |message, *|
      diagnostics << JSON.parse(message.delete_prefix("coworker grant migration: ")) if message.start_with?("coworker grant migration: ")
    end

    migration.up

    expect(diagnostics).to include(include("errors" => include(include("grant_id" => grant.id))))
  end

  it "revokes migrated rules on rollback and reports preserved legacy rows" do
    grant = coworker.grants.create!(capability: "workspace.files", approval_policy: "queue")
    unrelated = coworker.permission_rules.update!(capability: "syrus.read_jobs", approval_policy: "confirm", actor: owner)
    migration.up
    migrated = PermissionRule.active.where(source: "coworker_grant_migration").to_a
    expect(migrated).not_to be_empty
    expect(unrelated).not_to be_empty
    allow(migration).to receive(:say)

    migration.down

    expect(migrated.map(&:reload)).to all(have_attributes(revoked_at: be_present, revoked_by_user: owner))
    expect(unrelated.map(&:reload)).to all(have_attributes(revoked_at: nil))
    expect(coworker.grants.reload).to include(grant)
    expect(migration).to have_received(:say).with(/revoked #{migrated.size} migrated rules/)
  end
end
