require "rails_helper"
require_relative "../../support/backup_artifacts"

RSpec.describe "Local backup jobs", type: :job do
  include BackupArtifacts

  around { |example| with_backup_storage { |root| @root = root; example.run } }

  it "creates then applies retention" do
    prior = completed_backup(@root, at: 1.hour.ago)
    allow(Syrus::Host::Events).to receive(:publish).and_call_original
    # Give the snapshotter a small isolated database, independent of the test transaction.
    source = @root.join("source.sqlite3")
    SQLite3::Database.new(source.to_s) do |db|
      db.execute("CREATE TABLE active_storage_blobs (id INTEGER, key TEXT, byte_size INTEGER, content_type TEXT, checksum TEXT)")
    end
    allow(LocalBackups::DatabaseSnapshot).to receive(:for).and_return(LocalBackups::SqliteSnapshot.new(source:))
    allow(Syrus::Host::DiskUsage).to receive(:read).and_return(Struct.new(:available_bytes, :total_bytes).new(10.terabytes, 20.terabytes))

    LocalBackups::CreateJob.perform_now(reason: "manual")

    backup = LocalBackups::Backup.where(state: "completed", reason: "manual").sole
    expect(@root.join(backup.artifact_relative_path, "manifest.json")).to exist
    expect(prior.reload.state).to eq("deleted")
    expect(Syrus::Host::Events).to have_received(:publish).with(
      "local_backups.backup.completed", hash_including(backup_uuid: backup.uuid, stored_bytes: backup.stored_bytes)
    )
  end

  it "runs cleanup and retention maintenance" do
    partial = @root.join(".abandoned.partial").tap(&:mkdir)
    File.utime(3.days.ago.to_time, 3.days.ago.to_time, partial)
    old = completed_backup(@root, at: 2.hours.ago)
    latest = completed_backup(@root, at: 1.hour.ago)

    LocalBackups::MaintenanceJob.perform_now

    expect(partial).not_to exist
    expect(old.reload.state).to eq("deleted")
    expect(latest.reload.state).to eq("completed")
  end

  it "deletes the requested backup and respects retention protection" do
    old = completed_backup(@root, at: 2.hours.ago)
    latest = completed_backup(@root, at: 1.hour.ago)

    LocalBackups::DeleteJob.perform_now(old.id)

    expect(old.reload.state).to eq("deleted")
    expect(@root.join(old.artifact_relative_path)).not_to exist
    expect { LocalBackups::DeleteJob.perform_now(latest.id) }.to raise_error(ArgumentError)
    expect(latest.reload.state).to eq("completed")
  end
end
