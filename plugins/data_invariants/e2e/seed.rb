reader = Syrus::Host::Users.where(email_address: "ada@syrus.local").first!
# The main sidebar is hidden until this operator has started onboarding.
Syrus::Host::ChatSessionRecord.where(user: reader, onboarding: true).first_or_create!(title: "Inventory setup")
target = DataInvariants::Target.find_or_create_by!(name: "Preview inventory", adapter: "syrus")
rule = target.rules.find_or_create_by!(name: "Missing owners")
rule.view_grants.find_or_create_by!(resource: "rules", user_id: reader.id)

# Browser tests exercise authorization and SQL rejection without a network read.
admin = Syrus::Host::Users.find_by(email_address: "demo@syrus.local")
context = Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: admin)
external = DataInvariants::Target.find_or_create_by!(name: "External inventory", adapter: "postgresql") do |record|
  credential = CredentialStore::Credential.create!(name: "Inventory preview", created_by: admin, scope_type: "instance",
    credential_type: "credential_store.postgresql_connection", payload: "fixture-only", allowed_tools: [ "data_invariants" ],
    allowed_surfaces: %w[admin api], target_constraints: { allowed_hosts: [ "inventory.invalid" ] })
  attributes = { label: "Inventory reader", host: "inventory.invalid", port: 5432, username: "reader",
    default_database: "inventory", default_schema: "public" }
  profile = Syrus::Host::DatabaseProfiles.save_postgresql!(context:, attributes:) { credential.id }
  record.assign_attributes(connection_id: profile.id, credential_id: credential.id)
end
external.action_grants.find_or_create_by!(user_id: reader.id, action: "test")
