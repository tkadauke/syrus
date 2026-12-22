require "rails_helper"

RSpec.describe ProviderAccount do
  it "inherits the provider threshold and permits a zero per-account override" do
    user = Factories.user(claude_oauth_token: "token", provider_availability_pause_thresholds: { "claude" => 20 })
    account = user.default_provider_account("claude")

    expect(account.effective_proactive_pause_threshold).to eq(20)

    account.update!(proactive_pause_threshold: 0)
    expect(account.effective_proactive_pause_threshold).to eq(0)
  end
  let(:user) { Factories.user }

  def create_account(**attributes)
    described_class.create!({
      user: user,
      provider_key: "claude",
      authentication_kind: "oauth_token",
      credential_payload: { "claude_oauth_token" => "oat-secret" },
      position: 0
    }.merge(attributes))
  end

  it "assigns a stable opaque public identifier and encrypts credentials at rest" do
    account = create_account
    stored = described_class.connection.select_value(
      "SELECT credential_payload FROM provider_accounts WHERE id = #{account.id}"
    )

    expect(account.public_id).to match(/\A[0-9a-f-]{36}\z/)
    expect(account.reload.credential_payload).to eq("claude_oauth_token" => "oat-secret")
    expect(stored).not_to include("oat-secret")
  end

  it "scopes labels to an owner's provider without using them as identifiers" do
    first = create_account(label: "Work")
    duplicate = described_class.new(
      user: user,
      provider_key: "claude",
      authentication_kind: "oauth_token",
      credential_payload: {},
      label: "work",
      position: 1
    )

    expect(duplicate).not_to be_valid
    expect(duplicate.errors[:label]).to be_present
    expect(first.public_id).not_to eq(first.label)
    expect(create_account(user: Factories.user, label: "Work").label).to eq("Work")
  end

  it "requires deterministic positions and positive optional weights" do
    create_account(position: 2)

    duplicate = described_class.new(
      user: user,
      provider_key: "claude",
      authentication_kind: "oauth_token",
      credential_payload: {},
      position: 2,
      weight: 0
    )

    expect(duplicate).not_to be_valid
    expect(duplicate.errors[:position]).to be_present
    expect(duplicate.errors[:weight]).to be_present
  end

  it "exposes enabled accounts in deterministic order and resolves the default" do
    default = create_account
    create_account(position: 2, label: "Later")
    create_account(position: 1, label: "Disabled", enabled: false)

    expect(user.default_provider_account("claude")).to eq(default)
    expect(user.enabled_provider_accounts("claude").pluck(:position)).to eq([ 0, 2 ])
  end

  it "keeps singular credential writes synchronized during the compatibility rollout" do
    user.update!(claude_oauth_token: "oat-one")

    account = user.default_provider_account("claude")
    expect(account.credential_payload).to eq("claude_oauth_token" => "oat-one")

    user.clear_credential!("claude_oauth_token")

    expect(user.provider_accounts.where(provider_key: "claude")).to be_empty
  end
  it "pins workflow, run, and captured session provenance to one account" do
    user.update!(claude_oauth_token: "legacy-token")
    account = user.default_provider_account("claude")
    job = Factories.job(repository: Factories.repository(user: user), agent_provider: "claude")
    workflow = job.latest_workflow
    run = workflow.runs.first

    session = run.create_provider_session!(provider: "claude", session_id: "sticky-session")

    expect(workflow.provider_account).to eq(account)
    expect(run.provider_account).to eq(account)
    expect(session.provider_account).to eq(account)
    expect(account.safe_reference).to include(id: account.public_id)
    expect(account.safe_reference.to_json).not_to include("legacy-token")
  end

  it "keeps legacy-only provider plugins compatible with the migrated default account" do
    legacy_provider = Class.new(AgentProviders::Base) do
      def self.configured_for_user?(user) = user.claude_oauth_token.present?
    end
    user.update!(claude_oauth_token: "legacy-token")

    expect(legacy_provider.configured_for_account?(user.default_provider_account("claude"), user: user)).to be(true)
    expect(legacy_provider.configured_for_account?(create_account(position: 1), user: user)).to be(false)
  end


  it "rejects a resumable session pinned to another user's provider account" do
    user.update!(claude_oauth_token: "owner-token")
    other_user = Factories.user(claude_oauth_token: "other-token")
    run = Factories.job(repository: Factories.repository(user: user), agent_provider: "claude").initial_run

    session = run.build_provider_session(
      provider: "claude",
      provider_account: other_user.default_provider_account("claude"),
      session_id: "wrong-owner"
    )

    expect(session).not_to be_valid
    expect(session.errors[:provider_account]).to include("must belong to the resumable user and match the session provider")
  end

  describe "subscription names" do
    def id_token_for(email)
      payload = Base64.urlsafe_encode64({ email: email }.to_json, padding: false)
      "header.#{payload}.signature"
    end

    it "generates deterministic provider-specific names for credentials without an email" do
      names = 3.times.map do |position|
        create_account(position: position, credential_payload: { "claude_oauth_token" => "t#{position}" }).label
      end

      expect(names).to eq([ "Claude Code - Subscription 1", "Claude Code - Subscription 2", "Claude Code - Subscription 3" ])
    end

    it "skips generated numbers already taken by renamed or custom accounts" do
      create_account(position: 0, label: "claude code - subscription 2")
      second = create_account(position: 1)

      expect(second.label).to eq("Claude Code - Subscription 3")
    end

    it "names accounts after the provider identity email and resolves duplicates" do
      first = described_class.new(user: user, provider_key: "claude", authentication_kind: "claude_oauth_token", credential_payload: { "claude_oauth_token" => "a" }, position: 0)
      first.identity_email = "thomas@example.com"
      first.save!
      second = described_class.new(user: user, provider_key: "claude", authentication_kind: "claude_oauth_token", credential_payload: { "claude_oauth_token" => "b" }, position: 1)
      second.identity_email = "Thomas@example.com"
      second.save!

      expect(first.label).to eq("Claude Code - thomas@example.com")
      expect(second.label).to eq("Claude Code - Thomas@example.com (2)")
    end

    it "derives the email for Codex ChatGPT logins from the id_token" do
      auth_json = { tokens: { id_token: id_token_for("dev@example.com") } }.to_json
      account = create_account(
        provider_key: "codex",
        authentication_kind: "chatgpt_login",
        credential_payload: { "codex_auth_mode" => "chatgpt_login", "codex_auth_json" => auth_json }
      )

      expect(account.label).to eq("Codex - dev@example.com")
    end

    it "allows the same generated name for different users and providers" do
      other = Factories.user
      create_account(label: "Work")

      expect(described_class.new(user: other, provider_key: "claude", authentication_kind: "x", credential_payload: {}, position: 0, label: "Work")).to be_valid
      expect(described_class.new(user: user, provider_key: "codex", authentication_kind: "x", credential_payload: {}, position: 0, label: "Work")).to be_valid
    end

    it "does not require a name on legacy rows that never had one" do
      account = create_account
      account.update_column(:label, nil)

      expect(account.reload.update(enabled: false)).to be(true)
      expect(account.display_label).to eq("Claude Code 1")
      expect(account.update(label: "")).to be(false)
    end
  end
end
