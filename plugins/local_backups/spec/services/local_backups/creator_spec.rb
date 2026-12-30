require "rails_helper"
require_relative "../../support/backup_artifacts"

RSpec.describe LocalBackups::Creator do
  include BackupArtifacts
  self.use_transactional_tests = false

  let(:capacity) do
    LocalBackups::CapacityAdmission.new(root: @root, available_bytes: 10.terabytes, capacity_bytes: 20.terabytes)
  end

  around do |example|
    LocalBackups::ObjectHold.delete_all
    LocalBackups::Backup.delete_all
    ActiveStorage::Attachment.delete_all
    ActiveStorage::Blob.delete_all
    Dir.mktmpdir do |directory|
      @root = LocalBackups::StorageRoot.new(configured: directory, data_root: nil)
      begin
        example.run
      ensure
        Pathname.new(directory).find { |path| File.chmod(path.directory? ? 0o700 : 0o600, path) }
      end
    end
  ensure
    LocalBackups::ObjectHold.delete_all
    LocalBackups::Backup.delete_all
    ActiveStorage::Attachment.delete_all
    ActiveStorage::Blob.delete_all
    FileUtils.rm_rf(ActiveStorage::Blob.service.root)
  end

  it "streams and seals every selected Disk blob into an immutable artifact" do
    blob = create_blob("recover me")

    backup = described_class.new(root: @root, capacity:).call
    artifact = @root.path.join(backup.artifact_relative_path)
    manifest = LocalBackups::Manifest.read(artifact.join("manifest.json")).attributes
    expect(manifest.dig("encryption", "key_fingerprints")).to include("primary", "deterministic", "derivation_salt")
    entry = manifest.dig("active_storage", "blobs").sole

    expect(backup.state).to eq("completed")
    expect(artifact.join(entry.fetch("relative_path")).binread).to eq("recover me")
    expect(artifact.stat.mode & 0o777).to eq(0o500)
    expect(artifact.join("manifest.json").stat.mode & 0o777).to eq(0o400)
    expect(entry.fetch("id")).to eq(blob.id)
  end

  it "fails closed when a selected blob is corrupt" do
    blob = create_blob("expected")
    ActiveStorage::Blob.service.upload(blob.key, StringIO.new("corrupt"))

    expect { described_class.new(root: @root, capacity:).call }
      .to raise_error(LocalBackups::DiskBlobExporter::InvalidBlob)

    expect(LocalBackups::Backup.last.state).to eq("failed")
    expect(@root.path.glob("syrus-backup-v1-*")).to be_empty
  end

  it "preserves prior sealed artifacts across crashes in every construction phase" do
    prior = @root.path.join("syrus-backup-v1-prior").tap(&:mkdir)
    prior.join("marker").write("valid")
    create_blob("selected")

    %i[partial_created database_snapshotted objects_held objects_exported ready_to_seal].each do |crash_phase|
      crash = Class.new(StandardError)
      hook = ->(phase) { raise crash if phase == crash_phase }

      expect { described_class.new(root: @root, capacity:, phase_hook: hook).call }
        .to raise_error(crash)

      expect(prior.join("marker").read).to eq("valid")
      expect(LocalBackups::Backup.last.state).to eq("failed")
      expect(LocalBackups::ObjectHold.all).to be_empty
      expect(@root.path.join(LocalBackups::Backup.last.artifact_relative_path)).to be_directory
    end

    expect(@root.path.glob(".*.partial").map(&:basename).map(&:to_s))
      .to match_array(LocalBackups::Backup.where(state: "failed").pluck(:artifact_relative_path))
  end

  it "rejects a second installation-wide creator while the lease is held" do
    lease = LocalBackups::Lease.new(root: @root)

    lease.synchronize do
      expect { described_class.new(root: @root, capacity:).call }
        .to raise_error(LocalBackups::Lease::Busy)
    end
  end

  it "blocks purge while a captured object is held" do
    ActiveStorage::Blob.prepend(LocalBackups::PurgeGuard) unless ActiveStorage::Blob < LocalBackups::PurgeGuard
    blob = create_blob("held")
    backup = LocalBackups::Backup.create!(
      uuid: SecureRandom.uuid, state: "exporting_objects", artifact_relative_path: ".partial",
      manifest_version: "1.0", logical_bytes: 0, stored_bytes: 0, blob_count: 0
    )
    backup.object_holds.create!(active_storage_blob_id: blob.id, storage_key: blob.key)

    expect { blob.purge }.to raise_error(LocalBackups::PurgeGuard::ObjectHeld)
    expect(ActiveStorage::Blob).to exist(blob.id)
  end

  it "blocks a concurrent purge while a MySQL snapshot is being captured" do
    ActiveStorage::Blob.prepend(LocalBackups::PurgeGuard) unless ActiveStorage::Blob < LocalBackups::PurgeGuard
    blob = create_blob("captured by mysql")
    purge_result = Queue.new
    snapshotter = LocalBackups::MysqlSnapshot.new
    allow(snapshotter).to receive(:estimate_bytes).and_return(1)
    allow(snapshotter).to receive(:create) do |destination|
      purge = Thread.new do
        blob.purge
        purge_result << :purged
      rescue StandardError => error
        purge_result << error
      end
      purge.join
      destination.binwrite("compressed logical dump")
      LocalBackups::MysqlSnapshot::Result.new(
        path: destination, client_version: "8.4.1", server_version: "8.4.1",
        schema_version: 1, bytes: destination.size, integrity: "transactionally consistent logical dump"
      )
    end

    backup = described_class.new(root: @root, capacity:, snapshotter:).call

    expect(purge_result.pop).to be_a(LocalBackups::PurgeGuard::ObjectHeld)
    expect(ActiveStorage::Blob).to exist(blob.id)
    expect(backup).to have_attributes(state: "completed", database_adapter: "mysql2")
  end

  it "does not write a partial artifact when capacity admission fails" do
    denied = LocalBackups::CapacityAdmission.new(root: @root, available_bytes: 0, capacity_bytes: 100)

    expect { described_class.new(root: @root, capacity: denied).call }
      .to raise_error(LocalBackups::CapacityAdmission::InsufficientSpace)

    expect(@root.path.glob(".*.partial")).to be_empty
  end

  it "reclaims eligible backups before retrying capacity admission" do
    oldest = completed_backup(@root.path, at: 3.hours.ago)
    spare = completed_backup(@root.path, at: 2.hours.ago)
    completed_backup(@root.path, at: 1.hour.ago)
    # Model the filesystem returning ten bytes as soon as the oldest artifact is removed.
    admission = LocalBackups::CapacityAdmission.new(root: @root)
    observed_space = []
    allow(admission).to receive(:admit!) do |**|
      free = @root.path.join(oldest.artifact_relative_path).exist? ? 10 : 20
      observed_space << free
      LocalBackups::CapacityAdmission.new(root: @root, available_bytes: free, capacity_bytes: 100,
        absolute_reserve: 0, percent_reserve: 0).admit!(database_bytes: 0, blob_bytes: 10)
    end

    expect(described_class.new(root: @root, capacity: admission).call.state).to eq("completed")
    expect(observed_space.last).to eq(20)
    expect(oldest.reload.state).to eq("deleted")
    expect(spare.reload.state).to eq("completed")
  end

  def create_blob(content)
    ActiveStorage::Blob.create_and_upload!(
      io: StringIO.new(content), filename: "backup.txt", content_type: "text/plain"
    )
  end
end
