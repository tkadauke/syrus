require "rails_helper"

RSpec.describe "SourceTransfer model conformance", :runtime_source do
  example = FormalConformance.cases("source_transfer").sole

  it "resumes a real interrupted multi-part blob and commits its announced fingerprint" do
    expect(example.fetch("interrupted")).to be true
    repo = make_repo("Big.swift" => "0123456789abcdef" * 3)
    worker_root = Dir.mktmpdir("source-transfer-conformance")
    store = RuntimeRelay::SourceStore.new(root: worker_root)
    relay = RuntimeSourceHelpers::FakeWorkerRelay.new(RuntimeRelay::SourceHandler.new(store: store))
    content = File.binread(File.join(repo, "Big.swift"))
    sha = Digest::SHA256.hexdigest(content)
    store.put_part("7", sha256: sha, offset: 0,
      data: Base64.strict_encode64(content.byteslice(0, 16)), final: false)

    status = store.status("7")
    result = nil
    stub_const("RuntimeRelay::SourceStore::MAX_PART_BYTES", 16)
    result = RuntimeRelay::SourceDelivery.ensure!(worker_key: "mac-1", session: 7,
      workspace_path: repo, relay: relay)

    resumed = relay.calls.find { |call| call[:method] == "put_part" && call[:params][:sha256] == sha }
    expect(status.fetch("partials").fetch(sha) / 16).to eq(example.fetch("resume_offset"))
    expect(resumed[:params][:offset]).to eq(16)
    expect(result.fingerprint == RuntimeRelay::SourceTree.build(repo).fingerprint).to eq(example.fetch("committed"))
    expect(File.binread(File.join(worker_root, "7", "tree", "Big.swift"))).to eq(content)
  ensure
    FileUtils.rm_rf([ repo, worker_root ].compact)
  end
end
