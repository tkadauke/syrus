require "rails_helper"
require Rails.root.join("plugins/local_backups/lib/local_backups/recovery")

# Conformance (formal/ORACLE.md): the fixture exhausts success/failure for the
# database promotion, object promotion, post-promotion checks, resume exit
# status, and resume side effect. It
# invokes the real Restore#call and uses real PromotionJournal filesystem
# replacements; only the surrounding restore adapters are test doubles.
RSpec.describe "RestoreRollback model conformance" do
  cases = FormalConformance.cases("restore_rollback")

  Adapter = Data.define(:name, :staged, :destination, :succeeds) do
    def stage! = staged.write("new #{name}")

    def promote!(journal)
      raise "#{name} promotion failed" unless succeeds
      journal.replace(destination, staged)
    end
  end

  it "covers every promotion, post-promotion, resume result, and resume side effect" do
    keys = %w[database_succeeds objects_succeed post_succeeds resume_succeeds resume_side_effect]
    expect(cases.size).to eq(32)
    expect(cases.map { |example| example.values_at(*keys) }.uniq.size).to eq(32)
  end

  cases.each do |example|
    outcomes = example.values_at("database_succeeds", "objects_succeed", "post_succeeds", "resume_succeeds", "resume_side_effect")

    it "agrees with Ruby for promotion/post/resume outcomes #{outcomes.join('/')}" do
      Dir.mktmpdir do |directory|
        root = Pathname.new(directory)
        destination = root.join("app").tap(&:mkpath)
        database = root.join("database").tap { |path| path.write("old database") }
        objects = root.join("objects").tap { |path| path.write("old objects") }
        marker = root.join("maintenance")
        resumed = root.join("resumed")
        output = StringIO.new
        bundle = instance_double(LocalBackups::Recovery::Bundle, validate!: true, manifest: {},
          identity_checksum: "checksum", path: root.join("bundle"))
        allow(LocalBackups::Recovery::Token).to receive(:valid?).and_return(true)

        adapters = [
          Adapter.new("database", root.join("database.staged"), database, example.fetch("database_succeeds")),
          Adapter.new("objects", root.join("objects.staged"), objects, example.fetch("objects_succeed"))
        ]
        allow(LocalBackups::Recovery::DatabaseRestore).to receive(:for).and_return(adapters.first)
        allow(LocalBackups::Recovery::ObjectRestore).to receive(:for).and_return(adapters.last)

        post_command = example.fetch("post_succeeds") ? "true" : "false"
        resume_parts = []
        resume_parts << "touch #{Shellwords.escape(resumed.to_s)}" if example.fetch("resume_side_effect")
        resume_parts << (example.fetch("resume_succeeds") ? "true" : "false")
        commands = {
          enter: "touch #{Shellwords.escape(marker.to_s)}; rm -f #{Shellwords.escape(resumed.to_s)}",
          drain: "true", verify_drained: "true",
          safety_backup: nil,
          rebuild: post_command, reconcile: "true", health_check: "true",
          resume: resume_parts.join("; ")
        }
        restore = LocalBackups::Recovery::Restore.new(bundle:, token: "token", token_secret: "secret",
          installation_id: "installation", destination:, database_destination: database,
          objects_destination: objects, safety_root: root.join("safety"), maintenance_marker: marker,
          commands:, output:, break_glass: true)

        failed = false
        begin
          restore.call
        rescue StandardError
          failed = true
        end

        rollback = if failed
          JSON.parse(output.string.lines.last).fetch("rollback").filter_map do |instruction|
            adapters.find { |adapter| instruction.include?(adapter.destination.to_s) }&.name
          end
        else
          []
        end
        ruby = { "failed" => failed, "resumed" => resumed.exist?, "rollback" => rollback }
        expect(ruby).to eq(example.slice("failed", "resumed", "rollback"))
      end
    end
  end
end
