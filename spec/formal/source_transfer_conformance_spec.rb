require "rails_helper"

RSpec.describe "SourceTransfer model conformance", :runtime_source do
  FormalConformance.cases("source_transfer").each do |example|
    it "matches a real transfer resumed after #{example.fetch('stored_chunks')} stored chunks" do
      expect(example.fetch("blob_matches")).to be true
      expect(example.fetch("fingerprint_matches")).to be true
      chunk_bytes = 16
      repo = make_repo("Big.swift" => "0123456789abcdef" * example.fetch("total_chunks"))
      worker_root = Dir.mktmpdir("source-transfer-conformance")
      store = RuntimeRelay::SourceStore.new(root: worker_root)
      relay = RuntimeSourceHelpers::FakeWorkerRelay.new(RuntimeRelay::SourceHandler.new(store: store))
      content = File.binread(File.join(repo, "Big.swift"))
      sha = Digest::SHA256.hexdigest(content)
      stored_bytes = example.fetch("stored_chunks") * chunk_bytes
      stub_const("RuntimeRelay::SourceStore::MAX_PART_BYTES", chunk_bytes)
      interruption = RuntimeRelay::Disconnected.new("injected mid-blob interruption")
      sent_chunks = 0
      relay.before_call = lambda do |method, params|
        next unless method == "put_part" && params[:sha256] == sha

        sent_chunks += 1
        if sent_chunks == example.fetch("stored_chunks") + 1
          raise interruption
        end
      end

      expect do
        RuntimeRelay::SourceDelivery.ensure!(worker_key: "mac-1", session: 7,
          workspace_path: repo, relay: relay)
      end.to raise_error(RuntimeRelay::Disconnected) { |error| expect(error).to equal(interruption) }

      status = store.status("7")
      relay.before_call = nil
      relay.calls.clear
      result = RuntimeRelay::SourceDelivery.ensure!(worker_key: "mac-1", session: 7,
        workspace_path: repo, relay: relay)

      resumed = relay.calls.find { |call| call[:method] == "put_part" && call[:params][:sha256] == sha }
      expect(status.fetch("partials").fetch(sha) / chunk_bytes).to eq(example.fetch("resume_offset"))
      expect(resumed[:params][:offset]).to eq(stored_bytes)
      expect(result.fingerprint == RuntimeRelay::SourceTree.build(repo).fingerprint).to eq(example.fetch("committed"))
      expect(File.binread(File.join(worker_root, "7", "tree", "Big.swift"))).to eq(content)
    ensure
      FileUtils.rm_rf([ repo, worker_root ].compact)
    end
  end
end
