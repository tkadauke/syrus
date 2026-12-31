require "rails_helper"

RSpec.describe CredentialStore::Credential do
  let_it_be(:owner) { Factories.user }
  let_it_be(:repo) { Factories.repository(user: owner) }

  def build_credential(**attrs)
    described_class.new({
      name: "Production deploy token",
      description: "Used by deployment tools.",
      credential_type: "k8s_cluster.kubeconfig",
      scope_type: "repository",
      scope_id: repo.id,
      created_by: owner,
      owner_user: owner,
      payload: { "token" => "ghp_secret-token" }.to_json,
      safe_metadata: { "host" => "github.com", "username" => "deploy-bot", "fingerprint" => "SHA256:abc", "namespace" => "default" },
      target_constraints: { "allowed_hosts" => [ "github.com" ], "allowed_url_prefixes" => [ "https://github.com/acme/" ], "allowed_kube_clusters" => [ "prod" ], "allowed_kube_namespaces" => [ "default" ] },
      allowed_surfaces: [ "workflow" ],
      allowed_tools: [ "git.push" ],
      last_rotated_at: 1.day.ago
    }.merge(attrs))
  end

  it "accepts a repository-scoped credential with safe metadata" do
    credential = build_credential

    expect(credential).to be_valid
  end

  it "round-trips payload through the encrypted text column" do
    credential = build_credential(payload: "secret-token")
    credential.save!

    reloaded = described_class.find(credential.id)

    expect(reloaded.payload).to eq("secret-token")
  end

  it "does not store plaintext payload material in the raw database column" do
    credential = build_credential(payload: "secret-token")
    credential.save!

    raw_value = ActiveRecord::Base.connection.select_value(
      "SELECT payload FROM credential_store_credentials WHERE id = #{credential.id}"
    )

    expect(raw_value.to_s).not_to include("secret-token")
  end

  it "accepts registered plugin-style dot-namespaced credential type names" do
    credential = build_credential(credential_type: "k8s_cluster.service_account")

    expect(credential).to be_valid
  end

  it "requires credential type names to match the plugin registry contract" do
    credential = build_credential(credential_type: "GitHub PAT")

    expect(credential).not_to be_valid
    expect(credential.errors[:credential_type]).to be_present
  end

  it "validates user, repository, team, and instance scopes against existing owners" do
    team = Team.create!(name: "Deployers")

    expect(build_credential(scope_type: "user", scope_id: owner.id)).to be_valid
    expect(build_credential(scope_type: "repository", scope_id: repo.id)).to be_valid
    expect(build_credential(scope_type: "team", scope_id: team.id)).to be_valid
    expect(build_credential(scope_type: "instance", scope_id: nil)).to be_valid

    missing_repo = build_credential(scope_type: "repository", scope_id: 123_456)
    expect(missing_repo).not_to be_valid
    expect(missing_repo.errors[:scope_id]).to be_present
  end

  it "requires instance scope to have no scope_id" do
    credential = build_credential(scope_type: "instance", scope_id: repo.id)

    expect(credential).not_to be_valid
    expect(credential.errors[:scope_id]).to be_present
  end

  it "requires active credential names to be unique within a scope" do
    build_credential(name: "deploy-token").save!

    duplicate = build_credential(name: "deploy-token")

    expect(duplicate).not_to be_valid
    expect(duplicate.errors[:name]).to be_present
  end

  it "allows a replacement name when the prior credential is inactive" do
    build_credential(name: "deploy-token", revoked_at: Time.current).save!

    expect(build_credential(name: "deploy-token")).to be_valid
  end

  it "rejects unsafe metadata keys and nested payload-like values" do
    [ { "unknown_field" => "value" }, { "context" => { "nested" => "value" } } ].each do |metadata|
      credential = build_credential(safe_metadata: metadata)
      expect(credential).not_to be_valid
      expect(credential.errors[:safe_metadata]).to be_present
    end

    # A secret-bearing key is also unsupported. Both checks report on the same field.
    credential = build_credential(safe_metadata: { "token" => "value" })
    expect(credential).not_to be_valid
    expect(credential.errors[:safe_metadata]).to include("must not include secret-bearing keys")
  end

  it "validates target constraints as constrained arrays" do
    [ { "allowed_hosts" => "github.com" }, { "secret_hosts" => [ "example.com" ] } ].each do |constraints|
      credential = build_credential(target_constraints: constraints)
      expect(credential).not_to be_valid
      expect(credential.errors[:target_constraints]).to be_present
    end
  end

  it "normalizes and validates allowed surfaces and tools" do
    credential = build_credential(
      allowed_surfaces: [ " workflow ", "workflow" ],
      allowed_tools: [ "git.push", "Bad Tool" ]
    )

    expect(credential).not_to be_valid
    expect(credential.allowed_surfaces).to eq([ "workflow" ])
    expect(credential.errors[:allowed_tools]).to be_present
  end

  it "tracks revocation and active status without deleting the credential" do
    credential = build_credential(revoked_at: Time.current)

    expect(credential).to be_revoked
    expect(credential).not_to be_active
  end

  it "is revocation-only and preserves access audit rows" do
    credential = build_credential
    credential.save!
    event = CredentialStore::CredentialAccessEvent.record!(
      credential: credential,
      surface: "workflow",
      action: "use",
      result: "allowed"
    )

    expect { credential.destroy! }
      .to raise_error(ActiveRecord::ReadOnlyRecord)
    expect(credential.reload.access_events).to include(event)
  end

  it "rejects a revocation timestamp before the last rotation" do
    credential = build_credential(
      last_rotated_at: Time.zone.parse("2026-10-02 10:00"),
      revoked_at: Time.zone.parse("2026-10-02 09:00")
    )

    expect(credential).not_to be_valid
    expect(credential.errors[:revoked_at]).to be_present
  end
end
