require "rails_helper"

RSpec.describe GithubAppInstallationSyncer do
  let_it_be(:admin) { Factories.user }
  let(:installations_url) { "https://api.github.com/app/installations" }
  let(:headers) { { "Content-Type" => "application/json" } }

  def stub_installations(payload, status: 200)
    stub_request(:get, installations_url).with(query: hash_including({}))
      .to_return(status: status, headers: headers, body: payload.to_json)
  end

  before do
    AppSetting.current.update!(github_app_id: 42, github_app_private_key_pem: OpenSSL::PKey::RSA.generate(2048).to_pem)
  end

  it "upserts installations and links matching repositories" do
    repo = Factories.repository(user: admin, owner: "acme")
    stub_installations([
      installation_payload(id: 1001, login: "acme", account_id: 2001)
    ])

    described_class.new(default_user: admin).sync

    installation = Installation.find_by!(github_installation_id: 1001)
    expect(installation.account_login).to eq("acme")
    expect(installation.repository_selection).to eq("all")
    expect(installation.removed_at).to be_nil
    expect(repo.reload.installation).to eq(installation)
    expect(AppSetting.current).to have_attributes(
      github_app_installation_sync_succeeded_at: be_present,
      github_app_installation_sync_records_seen: 1,
      github_app_installation_sync_error_class: nil,
      github_app_installation_sync_error_message: nil
    )
  end

  it "records and links only repositories exposed by a selected installation" do
    covered = Factories.repository(user: admin, owner: "acme", name: "covered", github_repository_id: 42)
    uncovered = Factories.repository(user: admin, owner: "acme", name: "uncovered", github_repository_id: 43)
    stub_installations([
      installation_payload(id: 1001, login: "acme", account_id: 2001).merge(repository_selection: "selected")
    ])
    stub_request(:post, "https://api.github.com/app/installations/1001/access_tokens")
      .to_return(headers: headers, body: { token: "installation-token", expires_at: 1.hour.from_now.iso8601 }.to_json)
    stub_request(:get, "https://api.github.com/installation/repositories").with(query: hash_including({}))
      .to_return(headers: headers, body: { repositories: [ { id: 42 } ] }.to_json)

    described_class.new(default_user: admin).sync

    installation = Installation.find_by!(github_installation_id: 1001)
    expect(installation).to have_attributes(repository_selection: "selected", selected_repository_ids: [ 42 ])
    expect(covered.reload.installation).to eq(installation)
    expect(uncovered.reload.installation).to be_nil
  end

  it "records failed sync diagnostics before reraising" do
    stub_installations({}, status: 401)

    expect {
      described_class.new(default_user: admin).sync
    }.to raise_error(Octokit::Unauthorized)

    expect(AppSetting.current).to have_attributes(
      github_app_installation_sync_started_at: be_present,
      github_app_installation_sync_error_class: "Octokit::Unauthorized"
    )
  end

  it "marks missing installations removed and unlinks repositories" do
    installation = Factories.installation(
      user: admin,
      github_installation_id: 1001,
      account_login: "acme",
      account_id: 2001,
      account_type: "Organization",
      installed_at: 1.day.ago
    )
    repo = Factories.repository(user: admin, owner: "acme", installation: installation)
    stub_installations([])

    freeze_time do
      described_class.new(default_user: admin).sync
      expect(installation.reload.removed_at).to eq(Time.current)
      expect(repo.reload.installation).to be_nil
    end
  end

  it "no-ops when the app is not registered" do
    AppSetting.current.update!(github_app_id: nil)

    described_class.new(default_user: admin).sync

    expect(WebMock).not_to have_requested(:get, installations_url).with(query: hash_including({}))
    expect(AppSetting.current.github_app_installation_sync_started_at).to be_nil
  end

  def installation_payload(id:, login:, account_id:)
    {
      id: id,
      account: { login: login, id: account_id, type: "Organization" },
      created_at: "2026-05-11T12:00:00Z"
    }
  end
end
