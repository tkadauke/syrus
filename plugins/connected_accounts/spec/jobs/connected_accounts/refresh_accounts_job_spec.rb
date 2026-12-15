require "rails_helper"

RSpec.describe ConnectedAccounts::RefreshAccountsJob do
  let(:user) { Factories.user }

  before { allow(ConnectedAccounts).to receive(:enabled?).and_return(true) }

  def create_account(label)
    credential = CredentialStore::Credential.create!(name: "oauth-#{label}", credential_type: "connected_accounts.oauth", scope_type: "user",
      scope_id: user.id, created_by: user, owner_user: user,
      payload: { access_token: "access-#{label}", refresh_token: "refresh-#{label}", expires_at: 1.minute.from_now.iso8601 }.to_json,
      safe_metadata: { "refreshable" => true }, target_constraints: { "allowed_url_prefixes" => [ "https://api.example/" ] },
      allowed_tools: [ "connected_accounts.broker" ])
    ConnectedAccounts::Account.create!(provider: "fake", display_label: label, granted_scopes: [ "fake.read" ], status: "connected",
      read_only: true, scope_ceiling: [ "fake.read" ], acting_modes: [ "as_self" ], owner_user: user,
      credential_store_credential: credential)
  end

  it "uses the consumed maintenance queue" do
    expect(described_class.queue_name).to eq("low_priority_maintenance")
  end

  it "fans the recurring batch out into independently retryable account jobs" do
    first = create_account("first@example.com")
    second = create_account("second@example.com")
    allow(ConnectedAccounts::TokenMaintenance).to receive(:call)

    expect { described_class.perform_now }.to have_enqueued_job(described_class).with(first.id)
      .and have_enqueued_job(described_class).with(second.id)
    expect(ConnectedAccounts::TokenMaintenance).not_to have_received(:call)
  end

  it "does not start overlapping retry chains for recent transient failures" do
    cooling_down = create_account("cooling-down@example.com")
    due_again = create_account("due-again@example.com")
    cooling_down.update!(last_error_at: 30.minutes.ago, last_error: "provider unavailable")
    due_again.update!(last_error_at: 2.hours.ago, last_error: "provider unavailable")

    queued_jobs = ActiveJob::Base.queue_adapter.enqueued_jobs
    previously_enqueued = queued_jobs.length
    described_class.perform_now
    account_ids = queued_jobs.drop(previously_enqueued).map { |job| job.fetch(:args).first }

    expect(account_ids).to contain_exactly(due_again.id)
  end

  it "runs maintenance for one account and lets transient failures use the job retry policy" do
    account = create_account("retry@example.com")
    allow(ConnectedAccounts::TokenMaintenance).to receive(:call).with(account).and_raise(ConnectedAccounts::Provider::TransientError, "try later")

    expect { described_class.perform_now(account.id) }.to have_enqueued_job(described_class).with(account.id)
  end
end
