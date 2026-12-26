require "rails_helper"

RSpec.describe ProviderRouting::ChatSelector do
  let(:user) { Factories.user(claude_oauth_token: "oat-test", codex_api_key: "sk-test", chat_provider: "codex") }
  let(:repository) { Factories.repository(user: user) }

  before do
    allow_any_instance_of(User).to receive(:promote_first_user_to_admin)
    allow(App::ProviderAvailability).to receive(:for_user).and_return(
      state: "available", usage: { remaining_percent: 20, observed_at: Time.current.iso8601 }
    )
  end

  def usage_rule(candidates:, role: "chat:planner", scope: [ "user", user.id ])
    ProviderRoutingRule.create!(
      scope_type: scope.first, scope_id: scope.last,
      trigger: { type: "chat_role", role: role },
      conditions: { usage: { provider: "codex", remaining_percent_less_than: 25 } },
      action: { strategy: "fallback_order", candidates: candidates }
    )
  end

  it "keeps the configured chat provider when no rule matches" do
    selection = described_class.call(user: user, repository: repository)

    expect(selection.provider).to eq("codex")
    expect(selection.source).to eq("default")
  end

  it "selects the first candidate of a matching chat-role usage rule" do
    usage_rule(candidates: [ { provider: "claude" }, { provider: "codex" } ])

    selection = described_class.call(user: user, repository: repository)

    expect(selection.provider).to eq("claude")
    expect(selection).to be_routed
    expect(selection.explanation).to include("selected_provider" => "claude")
  end

  it "honours repository-scoped rules" do
    usage_rule(candidates: [ { provider: "claude" } ], scope: [ "repository", repository.id ])

    expect(described_class.call(user: user, repository: repository).provider).to eq("claude")
  end

  it "ignores rules for another chat role" do
    usage_rule(candidates: [ { provider: "claude" } ], role: "chat:coding")

    expect(described_class.call(user: user, repository: repository).provider).to eq("codex")
    expect(described_class.call(user: user, repository: repository, role: "chat:coding").provider).to eq("claude")
  end

  it "falls back to the next candidate when the first is unavailable" do
    usage_rule(candidates: [ { provider: "claude" }, { provider: "codex" } ])
    allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", anything).and_return(state: "rate_limited")
    allow(App::ProviderAvailability).to receive(:for_user).with(user, "codex", anything).and_return(
      state: "available", usage: { remaining_percent: 20, observed_at: Time.current.iso8601 }
    )

    selection = described_class.call(user: user, repository: repository)

    expect(selection.provider).to eq("codex")
    expect(selection.explanation).to include("unavailable" => include("provider" => "claude"))
  end

  it "pins the account named by an account-specific candidate" do
    account = ProviderAccount.create!(
      user: user, provider_key: "claude", authentication_kind: "oauth_token",
      credential_payload: { "claude_oauth_token" => "second-token" }, position: 1
    )
    usage_rule(candidates: [ { provider: "claude", account_id: account.public_id } ])

    selection = described_class.call(user: user, repository: repository)

    expect(selection.provider).to eq("claude")
    expect(selection.account_id).to eq(account.public_id)
  end

  it "does not pin a repository rule account that belongs to another user" do
    repository_owner = Factories.user(email_address: "repository-owner@example.com")
    shared_repository = Factories.repository(user: repository_owner)
    account = ProviderAccount.create!(
      user: repository_owner, provider_key: "claude", authentication_kind: "oauth_token",
      credential_payload: { "claude_oauth_token" => "owner-token" }, position: 1
    )
    usage_rule(
      candidates: [ { provider: "claude", account_id: account.public_id } ],
      scope: [ "repository", shared_repository.id ]
    )

    selection = described_class.call(user: user, repository: shared_repository)

    expect(selection.provider).to eq("codex")
    expect(selection.account_id).to be_nil
    expect(selection.source).to eq("default")
  end

  it "lets an explicit provider override routing" do
    usage_rule(candidates: [ { provider: "claude" } ])

    selection = described_class.call(user: user, repository: repository, explicit_provider: "codex")

    expect(selection.provider).to eq("codex")
    expect(selection.source).to eq("explicit")
  end

  it "keeps the default when every routed candidate is exhausted" do
    usage_rule(candidates: [ { provider: "claude" } ])
    allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", anything).and_return(state: "rate_limited")

    expect(described_class.call(user: user, repository: repository).provider).to eq("codex")
  end
end
