require "rails_helper"

RSpec.describe RetentionArchiver do
  def decompressed_lines(archive)
    Zlib::GzipReader.new(StringIO.new(archive.archive_file.download)).read.lines.map { |line| JSON.parse(line) }
  end

  describe ".call" do
    it "raises for a retention_key that is not archivable" do
      expect {
        described_class.call(retention_key: :notification, scope: Notification.all, cutoff: Time.current)
      }.to raise_error(ArgumentError)
    end

    it "is a no-op and returns nil when the table's archive_before_delete setting is off (default)" do
      old = RunDiagnostic.create!(run: Factories.run, error_class: "X")
      old.update_columns(created_at: (RunDiagnostic.retention_window + 1.day).ago)

      result = described_class.call(retention_key: :run_diagnostic, scope: RunDiagnostic.prunable, cutoff: RunDiagnostic.retention_cutoff)

      expect(result).to be_nil
      expect(RetentionArchive.count).to eq(0)
      expect(RunDiagnostic.exists?(old.id)).to be true
    end

    it "is a no-op and returns nil when cutoff is nil" do
      set_retention_archive(:run_diagnostic, true)
      old = RunDiagnostic.create!(run: Factories.run, error_class: "X")
      old.update_columns(created_at: 10.years.ago)

      result = described_class.call(retention_key: :run_diagnostic, scope: RunDiagnostic.all, cutoff: nil)

      expect(result).to be_nil
      expect(RetentionArchive.count).to eq(0)
    end

    it "is a no-op and returns nil when the scope has no rows" do
      set_retention_archive(:run_diagnostic, true)
      RunDiagnostic.create!(run: Factories.run, error_class: "X") # fresh, not in scope below

      result = described_class.call(retention_key: :run_diagnostic, scope: RunDiagnostic.none, cutoff: Time.current)

      expect(result).to be_nil
      expect(RetentionArchive.count).to eq(0)
    end

    it "archives the scope's rows to a decompressible JSONL attachment, without deleting them" do
      set_retention_archive(:run_diagnostic, true)
      old_one = RunDiagnostic.create!(run: Factories.run, error_class: "OldOne")
      old_two = RunDiagnostic.create!(run: Factories.run, error_class: "OldTwo")
      [ old_one, old_two ].each { |r| r.update_columns(created_at: (RunDiagnostic.retention_window + 1.day).ago) }
      cutoff = RunDiagnostic.retention_cutoff

      archive = described_class.call(retention_key: :run_diagnostic, scope: RunDiagnostic.prunable, cutoff: cutoff)

      expect(archive).to be_a(RetentionArchive)
      expect(archive.retention_key).to eq("run_diagnostic")
      expect(archive.pruned_before).to be_within(1.second).of(cutoff)
      expect(archive.row_count).to eq(2)
      expect(archive.byte_size).to eq(archive.archive_file.byte_size)
      expect(archive.byte_size).to be > 0

      rows = decompressed_lines(archive)
      expect(rows.map { |row| row["error_class"] }).to contain_exactly("OldOne", "OldTwo")

      # RetentionArchiver only archives; RetentionPruner owns deletion.
      expect(RunDiagnostic.exists?(old_one.id)).to be true
      expect(RunDiagnostic.exists?(old_two.id)).to be true
    end

    it "bounds the number of diagnostics loaded per batch during serialization" do
      set_retention_archive(:run_diagnostic, true)
      3.times { |n| RunDiagnostic.create!(run: Factories.run, error_class: "Batch#{n}").update_columns(created_at: (RunDiagnostic.retention_window + 1.day).ago) }
      scope = RunDiagnostic.prunable

      batches = []
      subscriber = lambda do |*, payload|
        batches << payload[:record_count] if payload[:class_name] == "RunDiagnostic"
      end
      archive = ActiveSupport::Notifications.subscribed(subscriber, "instantiation.active_record") do
        described_class.call(retention_key: :run_diagnostic, scope: scope, cutoff: RunDiagnostic.retention_cutoff, batch_size: 2)
      end

      expect(batches).not_to be_empty
      expect(batches).to all(be <= 2)
      expect(decompressed_lines(archive).pluck("error_class")).to contain_exactly("Batch0", "Batch1", "Batch2")

      expect(archive.row_count).to eq(3)
    end

    it "creates exactly one RetentionArchive row per call, regardless of batch count" do
      set_retention_archive(:run_diagnostic, true)
      3.times { RunDiagnostic.create!(run: Factories.run, error_class: "X").update_columns(created_at: (RunDiagnostic.retention_window + 1.day).ago) }

      expect {
        described_class.call(retention_key: :run_diagnostic, scope: RunDiagnostic.prunable, cutoff: RunDiagnostic.retention_cutoff, batch_size: 1)
      }.to change { RetentionArchive.count }.by(1)
    end
  end
end
