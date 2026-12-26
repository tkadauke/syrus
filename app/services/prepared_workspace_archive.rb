require "digest"
require "json"
require "openssl"
require "active_storage/service/s3_service"

# Streams a prepared workflow workspace straight from `tar` through a
# low-cost gzip compressor and into the configured ActiveStorage service,
# without ever materializing the archive on local disk. When the service
# is S3-backed, bytes are pushed through a genuine multipart upload (via
# the AWS SDK's streaming uploader) so an incomplete upload can be aborted
# server-side; other services (e.g. Disk, used in dev/test) stream the
# same pipeline through their own #upload.
class PreparedWorkspaceArchive
  class ArchiveTooLargeError < StandardError; end
  class ArchivePipelineError < StandardError; end

  CONTENT_TYPE = "application/gzip".freeze
  MAX_BYTES = 1.gigabyte
  COMPRESSION_LEVEL = 1
  READ_CHUNK_SIZE = 1.megabyte
  ERROR_TAIL_BYTES = 64.kilobytes
  # 4: venv console scripts are relocatable; earlier trees named the
  # interpreter of the workspace they were built in.
  PREPARE_CACHE_FORMAT_VERSION = 4
  PREPARE_INPUT_FILES = %w[
    Gemfile
    Gemfile.lock
    package.json
    package-lock.json
    pnpm-lock.yaml
    yarn.lock
    pyproject.toml
    uv.lock
  ].freeze

  # A prepared tree is reused across revisions only when this fingerprint says
  # its prepare output cannot differ between them. The lockfiles in
  # PREPARE_INPUT_FILES are what make that claim for dependency installs. A
  # plan that runs commands but names none of them has no such evidence -- its
  # commands may generate files from the source itself (an Xcode project from
  # XcodeGen's project.yml lists every source file) -- so its fingerprint also
  # covers the source tree. Reusing one revision's generated project at another
  # revision compiled without the files that revision added.
  def self.prepare_fingerprint_for(plan, path: nil)
    inputs = prepare_inputs(path)
    Digest::SHA256.hexdigest(JSON.generate({
      "cache_format_version" => PREPARE_CACHE_FORMAT_VERSION,
      "worker_environment" => WorkerCapabilities.environment_fingerprint_metadata,
      "source" => plan.source,
      "note" => plan.note,
      "guessed" => plan.guessed?,
      "commands" => plan.commands,
      "inputs" => inputs,
      "source_tree" => (source_tree_for(path) if inputs.empty? && plan.commands.any?)
    }.compact))
  end

  def self.source_tree_for(path)
    return nil unless path && Pathname.new(path).join(".git").exist?

    GitRunner.new.run("rev-parse", "HEAD^{tree}", chdir: path.to_s).strip.presence
  rescue GitRunner::GitError
    nil
  end

  def self.prepare_inputs(path)
    return {} unless path

    root = Pathname.new(path)
    PREPARE_INPUT_FILES.each_with_object({}) do |relative_path, inputs|
      file = root.join(relative_path)
      inputs[relative_path] = Digest::SHA256.file(file).hexdigest if file.file?
    end
  end

  def self.publish!(...)
    new(...).publish!
  end

  def self.metadata(workflow:, snapshot:, plan:, path: nil)
    {
      "workflow_id" => workflow.id,
      "source_snapshot_id" => snapshot.id,
      "source_sha" => snapshot.source_sha,
      "source_ref" => snapshot.source_ref,
      "tree_sha" => snapshot.tree_sha,
      "prepare_cache_format_version" => PREPARE_CACHE_FORMAT_VERSION,
      "prepare_fingerprint" => prepare_fingerprint_for(plan, path: path),
      "worker_environment" => WorkerCapabilities.environment_fingerprint_metadata,
      "prepare_source" => plan.source,
      "max_bytes" => MAX_BYTES,
      "compressor" => (pigz_available? ? "pigz" : "gzip"),
      "compression_level" => COMPRESSION_LEVEL,
      "uploaded_at" => Time.current.iso8601
    }.compact
  end

  # Memoized for the life of the process: re-shelling out to check for
  # pigz on every publish would defeat the point of a cheap compressor.
  #
  # Any failure here means "compress with gzip", never "give up on the
  # archive". This probe is the only thing standing between a worker and
  # cross-workflow dependency reuse, and when it raised instead of answering,
  # every publish aborted and every workflow on every host re-ran the full
  # prepare -- minutes of `bundle install` per grader fanout -- because a
  # compressor probe could not create a temporary directory.
  def self.pigz_available?
    return @pigz_available if defined?(@pigz_available)

    @pigz_available = ProcessRunner.new(
      env: {}, command: [ "pigz", "--version" ], mounts: ProcessRunner.probe_mounts,
      network: "grader", timeout: 10, kind: "runtime_probe"
    ).capture.success?
  rescue StandardError
    @pigz_available = false
  end

  def initialize(workflow:, snapshot:, step:, path:, plan: nil, log: nil)
    @workflow = workflow
    @snapshot = snapshot
    @step = step
    @path = Pathname.new(path)
    @plan = plan || RepoPrepPlan.for(@path)
    @log = log
  end

  def publish!
    return false if already_published?

    # The archive is restored somewhere else, so venv scripts must not name
    # this workspace's interpreter by absolute path.
    PythonVenvRelocator.relocate!(@path)

    service = nil
    key = nil
    WorkerIoGate.synchronize do
      return false if already_published?

      service = ActiveStorage::Blob.service
      key = ActiveStorage::Blob.generate_unique_secure_token
      source = stream_archive!(service: service, key: key)

      blob = ActiveStorage::Blob.create_before_direct_upload!(
        key: key,
        filename: filename,
        byte_size: source.bytes,
        checksum: source.checksum,
        content_type: CONTENT_TYPE,
        metadata: metadata.merge("sha256" => source.sha256),
        service_name: service.name
      )
      unless @snapshot.attach_prepared_workspace_archive(blob)
        log("another worker published an archive for snapshot ##{@snapshot.id} first; discarding this upload")
        cleanup_partial_upload!(service, key)
        return false
      end
      log("uploaded prepared workspace archive for snapshot ##{@snapshot.id} " \
        "(#{source.bytes} bytes, #{self.class.pigz_available? ? "pigz" : "gzip"})")
      true
    end
  rescue ArchiveTooLargeError => e
    log("prepared archive upload skipped: #{e.message}")
    cleanup_partial_upload!(service, key)
    false
  rescue StandardError => e
    log("prepared archive upload failed; continuing without archive: #{e.class}: #{e.message}")
    cleanup_partial_upload!(service, key)
    false
  end

  def metadata
    self.class.metadata(workflow: @workflow, snapshot: @snapshot, plan: @plan, path: @path)
  end

  private

  def filename
    "workflow-source-snapshot-#{@snapshot.id}-prepared.tar.gz"
  end

  def already_published?
    @snapshot.prepared_workspace_archive.attached? &&
      prepared_archive_metadata_matches?(@snapshot.prepared_workspace_archive.blob.metadata)
  end

  def prepared_archive_metadata_matches?(metadata)
    metadata.to_h.slice(
      "workflow_id",
      "source_snapshot_id",
      "source_sha",
      "prepare_fingerprint"
    ) == self.metadata.slice(
      "workflow_id",
      "source_snapshot_id",
      "source_sha",
      "prepare_fingerprint"
    )
  end

  # Runs `tar | gzip -1` (or `tar | pigz -1`) as a pipeline and streams its
  # stdout straight into the destination service, tracking size and
  # integrity digests as bytes flow through -- no intermediate archive file.
  def stream_archive!(service:, key:)
    stdout, runner_threads = archive_pipeline
    stdout.binmode
    source = StreamingSource.new(stdout, max_bytes: MAX_BYTES)

    begin
      if service.is_a?(ActiveStorage::Service::S3Service)
        upload_via_s3_multipart(service: service, key: key, source: source)
      else
        service.upload(key, source, checksum: nil, content_type: CONTENT_TYPE)
      end
    ensure
      stdout.close unless stdout.closed?
      # Upload can stop consuming the stream early (most notably when the
      # size cap raises). Wait for the producer before its diagnostic Tempfile
      # and the surrounding workspace are cleaned up.
      runner_threads.each(&:join)
    end

    verify_pipeline!(runner_threads)
    source
  end

  def archive_pipeline
    reader, writer = IO.pipe
    reader.binmode
    writer.binmode
    compressor = compressor_command
    error_file = Tempfile.new("prepared-workspace-archive-errors")
    error_file.close
    script = '{ tar --exclude=./.syrus/immutable-checkouts -cf - -C "$1" . | "$2" "$3" -c; } 2>"$PROCESS_RUNNER_ARCHIVE_ERROR"'
    thread = Thread.new do
      ProcessRunner.new(
        env: { "PROCESS_RUNNER_ARCHIVE_ERROR" => error_file.path },
        command: [ "bash", "-o", "pipefail", "-c", script, "archive", @path.to_s, *compressor ],
        mounts: ProcessRunner.mounts(@path.dirname), network: "grader", timeout: 30.minutes,
        kind: "archive", workflow: @workflow, job: @workflow.job,
        on_output_chunk: ->(chunk) { writer.write(chunk) }
      ).run.tap do |result|
        log(read_error_tail(error_file.path).strip) unless result.success? || File.zero?(error_file.path)
      end
    ensure
      writer.close unless writer.closed?
      error_file.unlink
    end
    [ reader, [ thread ] ]
  end

  def compressor_command
    if self.class.pigz_available?
      ["pigz", "-#{COMPRESSION_LEVEL}", "-c"]
    else
      ["gzip", "-#{COMPRESSION_LEVEL}", "-c"]
    end
  end

  def read_error_tail(path)
    File.open(path, "rb") do |file|
      file.seek(-ERROR_TAIL_BYTES, IO::SEEK_END) if file.size > ERROR_TAIL_BYTES
      file.read(ERROR_TAIL_BYTES)
    end
  end

  def upload_via_s3_multipart(service:, key:, source:)
    options = { content_type: CONTENT_TYPE, **service.upload_options }

    if defined?(Aws::S3::TransferManager)
      Aws::S3::TransferManager.new(client: service.client.client).upload_stream(
        bucket: service.bucket.name, key: key, **options
      ) { |write_stream| copy_source_into(source, write_stream) }
    else
      service.bucket.object(key).upload_stream(**options) { |write_stream| copy_source_into(source, write_stream) }
    end
  rescue Aws::S3::MultipartUploadError => e
    # The uploader aborts the multipart upload itself before re-raising;
    # surface our own error (size limit) when that's what caused it.
    raise e.errors.find { |err| err.is_a?(ArchiveTooLargeError) } || e
  end

  def copy_source_into(source, write_stream)
    write_stream.binmode
    while (chunk = source.read(READ_CHUNK_SIZE))
      write_stream.write(chunk)
    end
  end

  def verify_pipeline!(runner_threads)
    results = runner_threads.map(&:value)
    return if results.all?(&:success?)

    raise ArchivePipelineError, "archive pipeline failed: " \
      "#{results.map { |result| "process exited #{result.exit_status}" }.join(", ")}"
  end

  def cleanup_partial_upload!(service, key)
    service&.delete(key) if key
  rescue StandardError
    nil
  end

  def log(message)
    @log&.call("[prepared_workspace_archive] #{message}", kind: "system")
  end

  # IO-like wrapper around the tar|compressor pipeline's stdout: tracks
  # bytes read and integrity digests in a single pass, and raises before
  # yielding another byte once the configured limit is exceeded, so the
  # upload aborts instead of ever buffering (or storing) an oversized
  # archive.
  class StreamingSource
    def initialize(io, max_bytes:)
      @io = io
      @max_bytes = max_bytes
      @bytes = 0
      @md5 = OpenSSL::Digest::MD5.new
      @sha256 = OpenSSL::Digest::SHA256.new
    end

    attr_reader :bytes

    def read(length = READ_CHUNK_SIZE, outbuf = nil)
      chunk = @io.read(length, outbuf)
      return nil if chunk.nil?

      @bytes += chunk.bytesize
      if @bytes > @max_bytes
        raise ArchiveTooLargeError, "#{@bytes} bytes exceeds #{@max_bytes} byte limit"
      end

      @md5 << chunk
      @sha256 << chunk
      chunk
    end

    def checksum
      @md5.base64digest
    end

    def sha256
      @sha256.hexdigest
    end
  end
end
