require "rails_helper"

RSpec.describe MacosWorkerRelease, "concurrent publication" do
  self.use_transactional_tests = false

  it "stores only the winning publisher's bytes and metadata for a canonical SHA" do
    sha = "abc" + SecureRandom.hex(10)
    results = Queue.new
    writers = [ sha, sha.upcase ].map do |revision|
      lambda do |barrier|
        barrier.wait(:publish)
        blob = described_class.store!(io: StringIO.new(revision), git_sha: revision, create_only: true,
          sha256: Digest::SHA256.hexdigest(revision), signature: revision, artifact_name: "worker.tar.gz")
        results << [ blob.id, revision ]
      rescue MacosWorkerRelease::AlreadyPublished
        results << :conflict
      end
    end
    run_concurrent_writers(writers, timeout: 60)
    stored = described_class.blob_for(sha)
    expect([ results.pop, results.pop ]).to contain_exactly(:conflict, [ stored.id, stored.metadata.fetch("signature") ])
    expect(stored.download).to eq(stored.metadata.fetch("signature"))
  ensure
    described_class.blob_for(sha)&.purge
  end
end
