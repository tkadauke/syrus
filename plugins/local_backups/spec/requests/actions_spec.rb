require "rails_helper"
require_relative "../support/backup_artifacts"

RSpec.describe "local_backups actions", type: :request do
  include BackupArtifacts

  let(:admin) { Factories.user(admin: true) }
  let(:plugin) { PluginRecord.find_by!(name: "local_backups") }

  before do
    plugin.update!(enabled: true)
    sign_in_as(admin)
  end

  around do |example|
    with_backup_storage { example.run }
  end

  def read(operation = "discover", account: admin.id, **params)
    body = { provider: "local_backups.backups", account:, route: "/", selection: [], query: "" }
    post "/api/v1/app/actions/#{operation}", params: body.merge(params), as: :json
    response.parsed_body.fetch("rows") if response.successful?
  end

  it "keeps a sealed backup downloadable across discovery and rescans, but rejects an older validation" do
    root = LocalBackups::StorageRoot.new
    capacity = LocalBackups::CapacityAdmission.new(root:, available_bytes: 10.terabytes, capacity_bytes: 20.terabytes)
    backup = LocalBackups::Creator.new(root:, capacity:).call
    path = "/api/v1/app/admin/local_backups"
    download = "#{path}/#{backup.uuid}/download"
    original = read("lookup", command: "download").find { |row| row["id"] == backup.uuid }
    get path
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("backups")).to include(include("uuid" => backup.uuid, "revision" => original.fetch("revision")))
    LocalBackups::Validator.new(root:).call(backup)
    target = read("lookup", command: "download").find { |row| row["id"] == backup.uuid }
    get path
    expect(response).to have_http_status(:ok)
    expect(backup.reload.verification_state).to eq("valid")
    get download, params: { account: admin.id, revision: original.fetch("revision") }
    expect(response).to have_http_status(:conflict)
    get download, params: { account: admin.id, revision: target.fetch("revision") }, headers: { "Range" => "bytes=0-99" }
    expect(response).to have_http_status(:partial_content)
    expect(response.body.bytesize).to eq(100)

    LocalBackups::Creator.new(root:, capacity:).call
    candidate = read("lookup", command: "delete").find { |row| row["id"] == backup.uuid }
    get path
    expect(response).to have_http_status(:ok)
    expect {
      delete "#{path}/#{backup.uuid}", params: { account: admin.id, revision: candidate.fetch("revision") }
    }.to have_enqueued_job(LocalBackups::DeleteJob).with(backup.id)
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
