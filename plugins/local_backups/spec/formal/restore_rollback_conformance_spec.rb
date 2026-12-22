require "rails_helper"
require Rails.root.join("plugins/local_backups/lib/local_backups/recovery")

# Conformance for RestoreRollback.lean. The fixture covers every modeled
# failure boundary through the real Restore#call. The second example drives
# PromotionJournal directly for arbitrary-length behavior beyond Restore's two
# concrete promotions.
RSpec.describe "Restore rollback model conformance" do
  cases = FormalConformance.cases("restore_rollback")

  def run_restore_case(failure)
    Dir.mktmpdir do |directory|
      root = Pathname.new(directory)
      bundle_path = create_restore_bundle(root)
      options, database, objects, marker, = restore_options(root, bundle_path)
      output = StringIO.new
      options[:output] = output
      resumed = root.join("resumed")
      options[:commands] = options[:commands].merge(
        resume: failure == "resume" ? "false" : "printf resumed > #{Shellwords.escape(resumed.to_s)}"
      )
      promoted = []
      hook_failure = {
        "before_promotion" => :staged,
        "after_database" => :database_promoted,
        "after_objects" => :objects_promoted
      }.fetch(failure, nil)
      options[:phase_hook] = lambda do |phase|
        promoted << "database" if phase == :database_promoted
        promoted << "objects" if phase == :objects_promoted
        raise "injected #{failure}" if phase == hook_failure
      end
      if failure == "post_promotion"
        options[:commands] = options[:commands].merge(health_check: "false")
      end

      failed = false
      begin
        LocalBackups::Recovery::Restore.new(**options).call
      rescue LocalBackups::Recovery::Error, RuntimeError
        failed = true
      end

      failure_payload = failed ? JSON.parse(output.string.lines.last) : nil
      rollback = Array(failure_payload&.fetch("rollback", nil)).filter_map do |instruction|
        next "database" if instruction.include?(database.to_s)
        next "objects" if instruction.include?(objects.to_s)
      end
      { "failed" => failed, "promoted" => promoted, "rollback" => rollback,
        "resumed" => resumed.exist?, "maintenance" => marker.exist? }
    end
  end

  # Helpers intentionally reproduce recovery_spec's real SQLite/Disk setup so
  # the conformance check does not stub either mirrored class.
  def create_restore_bundle(root)
    bundle = root.join("restore-bundle").tap(&:mkpath)
    database_dir = bundle.join("database").tap(&:mkpath)
    database = SQLite3::Database.new(database_dir.join("primary.sqlite3").to_s)
    database.execute("CREATE TABLE recovery_probe (value TEXT NOT NULL)")
    database.execute("INSERT INTO recovery_probe VALUES ('restored')")
    database.close
    blob = bundle.join("blobs/ab/cd/abcdef").tap { |path| path.dirname.mkpath }
    blob.binwrite("restored object")
    validation = bundle.join("validation.json").tap { |path| path.write("{}\n") }
    checksums = bundle.join("checksums.sha256")
    checked = [database_dir.join("primary.sqlite3"), blob, validation]
    checksums.write(checked.map { |path| "#{Digest::SHA256.file(path).hexdigest}  #{path.relative_path_from(bundle)}\n" }.join)
    manifest = {
      manifest_version: "1.0", backup_id: "restore-1", completed_at: "2026-11-20T00:00:00Z",
      artifact: { format: "directory", checksum_path: "checksums.sha256" },
      checksum: Digest::SHA256.file(checksums).hexdigest,
      database: { adapter: "sqlite3", path: "database/primary.sqlite3" },
      active_storage: { service: "Disk", blob_count: 1, blobs: [{ id: 1, relative_path: "blobs/ab/cd/abcdef",
        bundle_checksum: Digest::SHA256.file(blob).hexdigest }] }
    }
    bundle.join("manifest.json").write(JSON.generate(manifest))
    bundle
  end

  def restore_options(root, bundle_path)
    data = root.join("data").tap(&:mkpath)
    database = data.join("primary.sqlite3")
    SQLite3::Database.new(database.to_s).tap { |db| db.execute("CREATE TABLE old_state (value TEXT)"); db.close }
    objects = data.join("storage").tap(&:mkpath)
    objects.join("old").write("old object")
    safety_root = root.join("safety").tap(&:mkpath)
    marker = root.join("maintenance/active")
    bundle = LocalBackups::Recovery::Bundle.new(bundle_path)
    token = LocalBackups::Recovery::Token.issue(secret: "secret", artifact_checksum: bundle.identity_checksum,
      installation_id: "installation")
    [{ bundle:, token:, token_secret: "secret", installation_id: "installation", destination: data,
      database_destination: database, objects_destination: objects, safety_root:, maintenance_marker: marker,
      commands: { enter: "true", drain: "true", verify_drained: "true", safety_backup: nil,
        rebuild: "true", reconcile: "true", health_check: "true", resume: "true" }, break_glass: true },
      database, objects, marker]
  end

  it "exercises every model input" do
    expect(cases.map { |item| item.fetch("failure") }).to match_array(
      %w[before_promotion after_database after_objects post_promotion resume none]
    )
  end

  cases.each do |example|
    it "matches Restore and PromotionJournal when failure is #{example.fetch('failure')}" do
      expect(run_restore_case(example.fetch("failure"))).to eq(example.except("failure"))
    end
  end

  it "journals exactly every successful replacement in reverse order" do
    Dir.mktmpdir do |directory|
      root = Pathname.new(directory)
      journal = LocalBackups::Recovery::PromotionJournal.new(root:)
      destinations = 3.times.map do |index|
        destination = root.join("destination-#{index}").tap { |path| path.write("old") }
        staged = root.join("staged-#{index}").tap { |path| path.write("new") }
        journal.replace(destination, staged)
        destination
      end

      expect(journal.instructions).to eq(destinations.reverse.map.with_index do |destination, reverse_index|
        original_index = destinations.length - reverse_index - 1
        "replace #{destination} with #{root.join("rollback-#{original_index}-#{destination.basename}")}"
      end)
    end
  end
end
