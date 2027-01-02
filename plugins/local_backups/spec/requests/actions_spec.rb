require "rails_helper"

RSpec.describe "local_backups actions", type: :request do
  let(:admin) { Factories.user(admin: true) }
  let(:plugin) { PluginRecord.find_by!(name: "local_backups") }

  before do
    plugin.update!(enabled: true)
    sign_in_as(admin)
  end

  around do |example|
    previous = ENV["SYRUS_BACKUP_ROOT"]
    Dir.mktmpdir do |root|
      ENV["SYRUS_BACKUP_ROOT"] = root
      example.run
    end
  ensure
    ENV["SYRUS_BACKUP_ROOT"] = previous
  end

  def read(operation = "discover", account: admin.id, **params)
    body = { provider: "local_backups.backups", account:, route: "/", selection: [], query: "" }
    post "/api/v1/app/actions/#{operation}", params: body.merge(params), as: :json
    response.parsed_body.fetch("rows") if response.successful?
  end

  it "withdraws commands on disablement or loss of administrator access" do
    expect(read).to be_present
    member = Factories.user(global_role: "user")
    sign_in_as(member)
    expect(read(account: member.id)).to eq([])
    plugin.update!(enabled: false)
    read(account: member.id)
    expect(response).to have_http_status(:conflict)
  end

  it "binds pinning to completed versions and explains protected deletion" do
    backup = LocalBackups::Backup.create!(uuid: SecureRandom.uuid, artifact_relative_path: "sealed",
      state: "completed", manifest_version: "1", completed_at: Time.current)
    target = read("lookup", command: "pin").sole
    expect(target["id"]).to eq(backup.uuid)
    path = "/api/v1/app/admin/local_backups/#{backup.uuid}/pin"
    guard = { account: admin.id, revision: target.fetch("revision") }
    post path, params: guard, as: :json
    expect(backup.reload).to be_pinned
    delete path, params: guard, as: :json
    expect(response).to have_http_status(:conflict)
    expect(backup.reload).to be_pinned
    expect(read("lookup", command: "pin")).to be_empty
    current = read("lookup", command: "unpin").sole
    expect(read(current:)).to include(include("key" => "delete", "disabled" => be_present))
    expect(read("lookup", command: "delete")).to be_empty
  end
end
