require_relative "resolved_tmpdir"

module BackupArtifacts
  def with_backup_storage
    previous = ENV.to_h
    Dir.mktmpdir do |directory|
      ENV.update("SYRUS_BACKUP_ROOT" => directory, "SYRUS_BACKUP_KEEP_COUNT" => "1",
        "SYRUS_BACKUP_REQUIRE_VERIFIED_REPLICATION" => "0", "SYRUS_BACKUP_PARTIAL_RETENTION_HOURS" => "48")
      yield Pathname.new(directory)
    ensure
      # Sealed artifacts are read-only, including the directories.
      Pathname.new(directory).find { |path| path.chmod(0o700) if path.directory? }
    end
  ensure
    ENV.replace(previous)
  end

  def completed_backup(root, at:, bytes: 10)
    uuid = SecureRandom.uuid
    root.join(uuid).mkdir
    LocalBackups::Backup.create!(uuid:, state: "completed", reason: "scheduled", artifact_relative_path: uuid,
      manifest_version: LocalBackups::Manifest::VERSION, completed_at: at, validated_at: at,
      verification_state: "valid", stored_bytes: bytes)
  end
end
