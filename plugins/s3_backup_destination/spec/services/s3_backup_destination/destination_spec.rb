require "rails_helper"
require "stringio"

RSpec.describe S3BackupDestination::Destination do
  class MemoryS3Client
    Head = Data.define(:metadata, :content_length)
    Upload = Data.define(:upload_id)
    Part = Data.define(:etag)
    attr_reader :deleted, :objects, :multipart_uploads

    def initialize
      @objects = {}
      @uploads = {}
      @deleted = []
      @multipart_uploads = 0
    end

    def head_object(bucket:, key:)
      object = @objects.fetch([bucket, key]) { raise Aws::S3::Errors::NotFound.new(nil, "missing") }
      Head.new(metadata: object.fetch(:metadata), content_length: object.fetch(:body).bytesize)
    end

    def create_multipart_upload(bucket:, key:, metadata:)
      @multipart_uploads += 1
      @uploads["upload-1"] = { bucket:, key:, metadata:, parts: {} }
      Upload.new(upload_id: "upload-1")
    end

    def upload_part(bucket:, key:, upload_id:, part_number:, body:)
      @uploads.fetch(upload_id).fetch(:parts)[part_number] = body
      Part.new(etag: "etag-#{part_number}")
    end

    def complete_multipart_upload(bucket:, key:, upload_id:, multipart_upload:)
      upload = @uploads.delete(upload_id)
      @objects[[bucket, key]] = { metadata: upload.fetch(:metadata), body: upload.fetch(:parts).sort.to_h.values.join }
    end

    def abort_multipart_upload(bucket:, key:, upload_id:) = @uploads.delete(upload_id)
    def get_object(bucket:, key:) = @objects.fetch([bucket, key]).fetch(:body).scan(/.{1,7}/m) { |chunk| yield chunk }

    def delete_object(bucket:, key:)
      @deleted << [bucket, key]
      @objects.delete([bucket, key])
    end

    def head_bucket(bucket:) = true
  end

  let(:client) { MemoryS3Client.new }

  around do |example|
    previous_bucket = ENV["SYRUS_BACKUP_S3_BUCKET"]
    previous_prefix = ENV["SYRUS_BACKUP_S3_PREFIX"]
    ENV["SYRUS_BACKUP_S3_BUCKET"] = "recovery"
    ENV["SYRUS_BACKUP_S3_PREFIX"] = "sealed"
    example.run
  ensure
    previous_bucket.nil? ? ENV.delete("SYRUS_BACKUP_S3_BUCKET") : ENV["SYRUS_BACKUP_S3_BUCKET"] = previous_bucket
    previous_prefix.nil? ? ENV.delete("SYRUS_BACKUP_S3_PREFIX") : ENV["SYRUS_BACKUP_S3_PREFIX"] = previous_prefix
  end

  # Regression: parts were a fixed 8 MiB and S3 allows at most 10,000 parts
  # in one multipart upload, so a backup over about 80 GB could never upload.
  # The part size now grows with the artifact so it always fits.
  it "grows the part size so a large artifact fits in S3's part limit" do
    stub_const("#{described_class}::PART_SIZE", 4)
    stub_const("#{described_class}::MAX_PARTS", 3)
    part_numbers = []
    client.singleton_class.prepend(Module.new do
      define_method(:upload_part) do |**args|
        part_numbers << args.fetch(:part_number)
        super(**args)
      end
    end)
    body = "abcdefghijklmnopqrst"

    result = described_class.upload({ id: "big", checksum: { value: "source" }, io: StringIO.new(body) }, client:)

    expect(part_numbers.max).to be <= 3
    expect(client.objects.fetch([ "recovery", "sealed/big.tar" ]).fetch(:body)).to eq(body)
    expect(result.fetch(:bytes)).to eq(body.bytesize)
  end

  it "keeps at least the minimum part size for a small artifact" do
    expect(described_class.part_size_for(1)).to eq(described_class::PART_SIZE)
    expect(described_class.part_size_for(100 * 1024**3)).to be >= (100 * 1024**3) / described_class::MAX_PARTS
  end

  it "streams, verifies, reuses, materializes, and deletes an opaque remote artifact" do
    body = "portable recovery bundle" * 100
    first = described_class.upload(
      { id: "backup-uuid", checksum: { value: "source-checksum" }, io: StringIO.new(body) }, client:
    )
    expect(first.fetch(:remote_reference)).to start_with("s3:v1:")
    expect(first.fetch(:checksum)).to eq(Digest::SHA256.hexdigest(body))

    reused = described_class.upload(
      { id: "backup-uuid", checksum: { value: "source-checksum" }, io: StringIO.new(body) }, client:
    )
    expect(reused.fetch(:checksum)).to eq(first.fetch(:checksum))
    expect(client.multipart_uploads).to eq(1)

    client.objects.fetch(["recovery", "sealed/backup-uuid.tar"])[:body] = "corrupt"
    repaired = described_class.upload(
      { id: "backup-uuid", checksum: { value: "source-checksum" }, io: StringIO.new(body) }, client:
    )
    expect(repaired.fetch(:checksum)).to eq(first.fetch(:checksum))
    expect(client.multipart_uploads).to eq(2)
    expect(described_class.verify(first.fetch(:remote_reference), expected_checksum: first.fetch(:checksum), client:)).to include(verified: true)

    destination = StringIO.new
    result = described_class.materialize_local(
      first.fetch(:remote_reference), destination:, expected_checksum: first.fetch(:checksum), client:
    )
    expect(destination.string).to eq(body)
    expect(result.fetch(:checksum)).to eq(first.fetch(:checksum))

    expect(described_class.delete(first.fetch(:remote_reference), reason: "retention", client:)).to be(true)
    expect(client.deleted).to eq([["recovery", "sealed/backup-uuid.tar"]])
  end

  it "rejects corrupt remote content and redacts endpoint failures" do
    uploaded = described_class.upload(
      { id: "backup-uuid", checksum: { value: "source-checksum" }, io: StringIO.new("content") }, client:
    )
    expect do
      described_class.verify(uploaded.fetch(:remote_reference), expected_checksum: "0" * 64, client:)
    end.to raise_error(described_class::VerificationFailed, /did not match/)

    failing = Object.new
    def failing.head_bucket(bucket:) = raise("request https://user:secret@example.test/?token=private failed")
    health = described_class.health(client: failing)
    expect(health).to include(healthy: false)
    expect(health.fetch(:error)).not_to include("example.test", "private")
  end

  # NY21: the artifact source releases an expired upload only when no
  # configured destination claims its identity.
  describe "identity and configuration" do
    names = %w[SYRUS_BACKUP_S3_BUCKET SYRUS_BACKUP_S3_ACCESS_KEY_ID SYRUS_BACKUP_S3_SECRET_ACCESS_KEY]

    around do |example|
      previous = names.to_h { |name| [ name, ENV[name] ] }
      example.run
    ensure
      previous.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
    end

    it "claims the identity it pins uploads under" do
      expect(described_class.identity).to eq(described_class::IDENTITY)
    end

    it "is configured only with a bucket and both keys" do
      names.each { |name| ENV[name] = "set" }
      expect(described_class).to be_configured

      ENV.delete("SYRUS_BACKUP_S3_SECRET_ACCESS_KEY")
      expect(described_class).not_to be_configured
    end
  end
end
