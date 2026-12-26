require "rails_helper"
require "tmpdir"
require "tmpdir"

RSpec.describe PreparedWorkspaceArchive do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job_record(user: user, repository: repository, state: "running") }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "initial", state: "running") }
  let(:creator_step) { Step.create!(workflow: workflow, kind: "prepare", position: 0, state: "succeeded") }
  let(:snapshot) do
    WorkflowSourceSnapshot.create!(
      workflow: workflow,
      creator_step: creator_step,
      source_sha: "a" * 40,
      source_ref: "refs/heads/main",
      tree_sha: "b" * 40,
      published_at: Time.current
    )
  end
  let(:plan) do
    instance_double(
      RepoPrepPlan::Result,
      source: ".syrus.yml",
      note: nil,
      guessed?: false,
      commands: [ "bundle install" ]
    )
  end
  let(:workspace_dir) { Dir.mktmpdir("prepared-workspace-archive-spec") }

  subject(:archive) do
    described_class.new(workflow: workflow, snapshot: snapshot, step: creator_step, path: workspace_dir, plan: plan)
  end

  before do
    File.write(File.join(workspace_dir, "hello.txt"), "hello world\n" * 200)
    FileUtils.mkdir_p(File.join(workspace_dir, "nested"))
    File.write(File.join(workspace_dir, "nested", "file.txt"), "nested contents\n" * 50)
  end

  after do
    FileUtils.rm_rf(workspace_dir)
  end

  # A directory tar can never read: -C against it fails immediately (exit
  # 2) while the downstream compressor still emits a small valid (but
  # empty/garbage) stream, so the upload itself "succeeds" before the
  # producer failure is detected -- exactly the case the abort/cleanup
  # path exists for.
  let(:missing_path) { File.join(workspace_dir, "does-not-exist") }

  def failing_archive(fixed_key: nil)
    allow(ActiveStorage::Blob).to receive(:generate_unique_secure_token).and_return(fixed_key) if fixed_key
    described_class.new(workflow: workflow, snapshot: snapshot, step: creator_step, path: missing_path, plan: plan)
  end

  # The regression this guards against is a materialized `*.tar.gz` archive
  # file (the old `temporary_archive_path` used a
  # `syrus-prepared-workspace-*` prefix) -- the archiver is supposed to
  # stream and never touch local disk.
  #
  # Redirect Dir.tmpdir at an empty directory of our own for the duration of
  # an example. Snapshotting the real tmpdir was both host-dependent (macOS
  # keeps directories under /var/folders the running user cannot enter, and
  # Dir.glob raises EPERM rather than skipping them) and slow enough to
  # matter, since every example snapshots twice. A private tmpdir is exact:
  # anything the archiver materializes through Tempfile/Dir.tmpdir lands
  # here and nothing else does.
  around do |example|
    Dir.mktmpdir("syrus-archive-spec") do |dir|
      original = ENV["TMPDIR"]
      ENV["TMPDIR"] = dir
      begin
        example.run
      ensure
        ENV["TMPDIR"] = original
      end
    end
  end

  def tmp_snapshot
    Dir.glob(File.join(Dir.tmpdir, "**", "*.tar.gz")).to_set
  end

  describe "compressor selection" do
    it "prefers pigz -1 when pigz is available" do
      allow(described_class).to receive(:pigz_available?).and_return(true)

      expect(archive.send(:compressor_command)).to eq([ "pigz", "-1", "-c" ])
    end

    it "falls back to gzip -1 when pigz is not available" do
      allow(described_class).to receive(:pigz_available?).and_return(false)

      expect(archive.send(:compressor_command)).to eq([ "gzip", "-1", "-c" ])
    end

    # Regression: the probe ran with the application root as its working
    # directory, where `ProcessRunner#capture` could not create the directory
    # for its named pipes. The resulting Errno::EACCES escaped the probe and
    # aborted every archive publish, so no workflow could ever restore another
    # workflow's prepared dependency layer and every grader fanout re-ran the
    # full prepare on every host.
    it "reports pigz unavailable rather than raising when the probe cannot run" do
      described_class.remove_instance_variable(:@pigz_available) if described_class.instance_variable_defined?(:@pigz_available)
      allow(ProcessRunner).to receive(:new).and_raise(Errno::EACCES, "/rails/process-runner-capture")

      expect { described_class.pigz_available? }.not_to raise_error
      expect(described_class.pigz_available?).to be(false)
    ensure
      described_class.remove_instance_variable(:@pigz_available) if described_class.instance_variable_defined?(:@pigz_available)
    end

    it "probes somewhere writable instead of the application root" do
      described_class.remove_instance_variable(:@pigz_available) if described_class.instance_variable_defined?(:@pigz_available)
      captured = nil
      allow(ProcessRunner).to receive(:new) do |**kwargs|
        captured = kwargs[:mounts]
        instance_double(ProcessRunner, capture: instance_double(ProcessRunner::Result, success?: true))
      end

      described_class.pigz_available?

      expect(captured.workdir.to_s).to start_with(WorkflowWorkspace.data_root.to_s)
      expect(captured.workdir.to_s).not_to eq(Dir.pwd)
      expect(File.writable?(captured.workdir.to_s)).to be(true)
    ensure
      described_class.remove_instance_variable(:@pigz_available) if described_class.instance_variable_defined?(:@pigz_available)
    end
  end

  it "reads only the bounded tail of archive diagnostics" do
    diagnostics = File.join(workspace_dir, "diagnostics.log")
    File.binwrite(diagnostics, "x" * (described_class::ERROR_TAIL_BYTES * 2) + "fatal tail")

    tail = archive.send(:read_error_tail, diagnostics)

    expect(tail.bytesize).to eq(described_class::ERROR_TAIL_BYTES)
    expect(tail).to end_with("fatal tail")
  end

  it "waits for the archive producer when an upload stops early" do
    reader, writer = IO.pipe
    producer = instance_double(Thread)
    service = instance_double(ActiveStorage::Service::DiskService)
    allow(archive).to receive(:archive_pipeline).and_return([ reader, [ producer ] ])
    allow(service).to receive(:upload).and_raise(PreparedWorkspaceArchive::ArchiveTooLargeError)
    expect(producer).to receive(:join)

    expect {
      archive.send(:stream_archive!, service: service, key: "oversized")
    }.to raise_error(PreparedWorkspaceArchive::ArchiveTooLargeError)
  ensure
    reader&.close unless reader&.closed?
    writer&.close unless writer&.closed?
  end

  describe ".prepare_fingerprint_for" do
    it "separates prepared workspaces by worker capability environment" do
      allow(WorkerCapabilities).to receive(:environment_fingerprint_metadata)
        .and_return(worker_environment("linux"), worker_environment("macos"))

      first = described_class.prepare_fingerprint_for(plan)

      expect(described_class.prepare_fingerprint_for(plan)).not_to eq(first)
    end

    it "separates prepared workspaces when a dependency lockfile changes" do
      lockfile = Pathname.new(workspace_dir).join("Gemfile.lock")
      File.write(lockfile, "sqlite3 (2.10.1)\n")
      first = described_class.prepare_fingerprint_for(plan, path: workspace_dir)

      File.write(lockfile, "sqlite3 (2.10.2)\n")

      expect(described_class.prepare_fingerprint_for(plan, path: workspace_dir)).not_to eq(first)
    end

    # Regression: an iOS repository whose prepare runs `xcodegen generate` had
    # no lockfile, so one revision's prepared layer -- and the Xcode project
    # generated from that revision's sources -- was reused at a later revision
    # that added Swift files, and every landing build failed on missing types.
    context "with a plan that names no dependency lockfile" do
      def commit!(dir, file, body)
        File.write(File.join(dir, file), body)
        system("git", "-C", dir, "add", "-A", exception: true)
        system("git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.com",
               "commit", "-q", "-m", file, exception: true)
      end

      before { system("git", "-C", workspace_dir, "init", "-q", exception: true) }

      it "separates prepared workspaces by source tree" do
        commit!(workspace_dir, "project.yml", "sources: [App]\n")
        first = described_class.prepare_fingerprint_for(plan, path: workspace_dir)

        commit!(workspace_dir, "NewView.swift", "struct NewView {}\n")

        expect(described_class.prepare_fingerprint_for(plan, path: workspace_dir)).not_to eq(first)
      end

      it "keeps sharing prepared workspaces across revisions once a lockfile names the inputs" do
        commit!(workspace_dir, "Gemfile.lock", "sqlite3 (2.10.1)\n")
        first = described_class.prepare_fingerprint_for(plan, path: workspace_dir)

        commit!(workspace_dir, "app.rb", "puts 1\n")

        expect(described_class.prepare_fingerprint_for(plan, path: workspace_dir)).to eq(first)
      end
    end
  end

  # Regression: archives built before venv scripts were made relocatable are
  # still reused by fingerprint, so their broken console scripts would keep
  # failing graders until the fingerprint changes.
  it "retires prepared trees built with absolute venv interpreter paths" do
    expect(described_class::PREPARE_CACHE_FORMAT_VERSION).to be >= 4
  end

  describe "against the Disk-backed default service" do
    it "publishes the archive without ever writing a local archive file" do
      before_tmp_files = tmp_snapshot

      expect(archive.publish!).to eq(true)

      expect(tmp_snapshot - before_tmp_files).to be_empty
      expect(snapshot.reload.prepared_workspace_archive).to be_attached
      blob = snapshot.prepared_workspace_archive.blob
      expect(blob.byte_size).to be > 0
      expect(blob.checksum).to be_present
      expect(blob.metadata["sha256"]).to be_present
      expect(blob.metadata["compression_level"]).to eq(1)
    end

    # Regression: graders restore the archive in another directory, where a
    # venv console script naming this workspace's python failed to spawn.
    it "archives venv console scripts that run from wherever the archive is restored" do
      bin = File.join(workspace_dir, ".venv", "bin")
      FileUtils.mkdir_p(bin)
      File.write(File.join(bin, "pytest"), "#!#{bin}/python\nimport pytest\n")

      expect(archive.publish!).to eq(true)

      expect(File.read(File.join(bin, "pytest"))).to start_with("#!/bin/sh\n'''exec'")
    end

    it "is idempotent once metadata already matches the published archive" do
      expect(archive.publish!).to eq(true)
      first_blob_id = snapshot.reload.prepared_workspace_archive.blob.id

      expect(described_class.new(
        workflow: workflow, snapshot: snapshot, step: creator_step, path: workspace_dir, plan: plan
      ).publish!).to eq(false)

      expect(snapshot.reload.prepared_workspace_archive.blob.id).to eq(first_blob_id)
    end

    it "skips upload and leaves no local file when the archive exceeds the size cap" do
      stub_const("PreparedWorkspaceArchive::MAX_BYTES", 1)
      before_tmp_files = tmp_snapshot

      expect(archive.publish!).to eq(false)

      expect(tmp_snapshot - before_tmp_files).to be_empty
      expect(snapshot.reload.prepared_workspace_archive).not_to be_attached
    end

    it "cleans up the already-uploaded object when the tar producer fails" do
      service = ActiveStorage::Blob.service
      allow(service).to receive(:upload).and_call_original
      allow(service).to receive(:delete).and_call_original
      archive = failing_archive(fixed_key: "producer-failure-disk-key")

      expect(archive.publish!).to eq(false)

      expect(service).to have_received(:upload)
      expect(service).to have_received(:delete).with("producer-failure-disk-key")
      expect(service.exist?("producer-failure-disk-key")).to eq(false)
      expect(snapshot.reload.prepared_workspace_archive).not_to be_attached
    end
  end

  describe "against an S3-backed service" do
    let(:s3_client) do
      Aws::S3::Client.new(
        stub_responses: true,
        region: "us-east-1",
        access_key_id: "test-access-key",
        secret_access_key: "test-secret-key"
      )
    end
    let(:s3_service) do
      ActiveStorage::Service::S3Service.new(bucket: "syrus-test-bucket", client: s3_client).tap do |service|
        service.name = "test_s3"
      end
    end

    around do |example|
      previous_service = ActiveStorage::Blob.service
      registry = ActiveStorage::Blob.services
      registry.send(:services)[:test_s3] = s3_service
      ActiveStorage::Blob.service = s3_service
      example.run
    ensure
      ActiveStorage::Blob.service = previous_service
      registry.send(:services).delete(:test_s3)
    end

    it "streams the archive through a real multipart upload without writing a local archive file" do
      before_tmp_files = tmp_snapshot

      expect(archive.publish!).to eq(true)

      expect(tmp_snapshot - before_tmp_files).to be_empty
      operations = s3_client.api_requests.map { |request| request[:operation_name] }
      expect(operations.first(3)).to eq(%i[create_multipart_upload upload_part complete_multipart_upload])

      blob = snapshot.reload.prepared_workspace_archive.blob
      expect(blob.service_name).to eq("test_s3")
      expect(blob.byte_size).to be > 0
      expect(blob.checksum).to be_present
      expect(blob.metadata["sha256"]).to be_present
    end

    it "aborts the multipart upload and attaches nothing when the archive exceeds the size cap" do
      stub_const("PreparedWorkspaceArchive::MAX_BYTES", 1)
      before_tmp_files = tmp_snapshot

      expect(archive.publish!).to eq(false)

      expect(tmp_snapshot - before_tmp_files).to be_empty
      operations = s3_client.api_requests.map { |request| request[:operation_name] }
      expect(operations).to include(:abort_multipart_upload)
      expect(operations).not_to include(:complete_multipart_upload)
      expect(snapshot.reload.prepared_workspace_archive).not_to be_attached
    end

    it "aborts the multipart upload when a part upload fails" do
      s3_client.stub_responses(:upload_part, "InternalError")
      before_tmp_files = tmp_snapshot

      expect(archive.publish!).to eq(false)

      expect(tmp_snapshot - before_tmp_files).to be_empty
      operations = s3_client.api_requests.map { |request| request[:operation_name] }
      expect(operations).to include(:abort_multipart_upload)
      expect(snapshot.reload.prepared_workspace_archive).not_to be_attached
    end

    it "completes the multipart upload but deletes the object once a tar producer failure is detected" do
      archive = failing_archive(fixed_key: "producer-failure-s3-key")

      expect(archive.publish!).to eq(false)

      operations = s3_client.api_requests.map { |request| request[:operation_name] }
      expect(operations).to eq(%i[create_multipart_upload upload_part complete_multipart_upload delete_object])
      expect(s3_client.api_requests.last[:params][:key]).to eq("producer-failure-s3-key")
      expect(snapshot.reload.prepared_workspace_archive).not_to be_attached
    end
  end

  def worker_environment(os)
    {
      "capabilities" => { "os" => [ os ] },
      "runtime" => { "ruby_platform" => "#{os}-ruby" },
      "tool_versions" => { "ruby" => "ruby 3.4.10" }
    }
  end
end
