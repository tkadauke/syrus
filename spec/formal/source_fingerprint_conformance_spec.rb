require "rails_helper"

# Failure-injection conformance for SourceFingerprint.lean. Each example starts
# with a real installed tree, interrupts one real install boundary, and checks
# that any fingerprint SourceStore reports still identifies the visible tree.
RSpec.describe "SourceFingerprint model conformance", :runtime_source do
  cases = FormalConformance.cases("source_fingerprint")

  let(:root) { Dir.mktmpdir("source-fingerprint") }
  let(:store) { RuntimeRelay::SourceStore.new(root: root) }
  let(:session) { "conformance" }
  let(:tree) { Pathname.new(root).join(session, "tree") }

  after { FileUtils.rm_rf(root) }

  def entry(content)
    { "path" => "a.swift", "sha256" => Digest::SHA256.hexdigest(content), "size" => content.bytesize, "exec" => false }
  end

  def install(content, head:)
    item = entry(content)
    store.put_part(session, sha256: item["sha256"], offset: 0, data: Base64.strict_encode64(content), final: true)
    store.put_manifest_part(session, transfer: head, seq: 0, entries: [ item ])
    fingerprint = RuntimeRelay::SourceTree.fingerprint_for(head: head, entries: [ item ])
    store.commit(session, transfer: head, parts: 1, head: head, fingerprint: fingerprint)
  end

  def expect_report_to_match(old_fingerprint, new_fingerprint)
    reported = store.status(session)["fingerprint"]
    expected = tree.join("a.swift").read == "old" ? old_fingerprint : new_fingerprint
    expect(reported).to be_nil.or eq(expected)
  end

  cases.each do |example|
    fail_after_swap = example.fetch("fail_after_swap")
    boundary = fail_after_swap ? "after the tree swap" : "before the tree swap"
    method = fail_after_swap ? :write_manifest : :swap!

    it "preserves fingerprint safety when installation fails #{boundary}" do
      old_fingerprint = install("old", head: "old-head")["fingerprint"]
      new_entry = entry("new")
      new_fingerprint = RuntimeRelay::SourceTree.fingerprint_for(head: "new-head", entries: [ new_entry ])
      allow(store).to receive(method).and_raise(Errno::EIO, "injected failure")

      expect { install("new", head: "new-head") }.to raise_error(Errno::EIO)

      expect_report_to_match(old_fingerprint, new_fingerprint)
      expect(tree.join("a.swift").read == "new").to eq(example.fetch("tree_new"))
      expect(store.status(session)["fingerprint"].nil?).to eq(example.fetch("status_suppressed"))
    end
  end

  it "does not let installation interleave with a status manifest read" do
    old_fingerprint = install("old", head: "old-head")["fingerprint"]
    item = entry("new")
    new_fingerprint = RuntimeRelay::SourceTree.fingerprint_for(head: "new-head", entries: [ item ])
    store.put_part(session, sha256: item["sha256"], offset: 0, data: Base64.strict_encode64("new"), final: true)
    store.put_manifest_part(session, transfer: "new-head", seq: 0, entries: [ item ])
    reading = Queue.new
    release_read = Queue.new
    installer_started = Queue.new
    reached_swap = Queue.new
    status_reader = nil
    allow(store).to receive(:read_manifest).and_wrap_original do |original, *args|
      result = original.call(*args)
      if Thread.current == status_reader
        reading << true
        release_read.pop
      end
      result
    end
    allow(store).to receive(:swap!).and_wrap_original do |original, *args|
      reached_swap << true
      original.call(*args)
    end

    status_reader = Thread.new { store.status(session)["fingerprint"] }
    reading.pop
    installer = Thread.new do
      installer_started << true
      store.commit(session, transfer: "new-head", parts: 1, head: "new-head", fingerprint: new_fingerprint)
    end
    installer_started.pop

    expect { Timeout.timeout(0.2) { reached_swap.pop } }.to raise_error(Timeout::Error)
    release_read << true
    expect(status_reader.value).to eq(old_fingerprint)
    expect { Timeout.timeout(1) { reached_swap.pop } }.not_to raise_error
    installer.value
    expect(store.status(session)["fingerprint"]).to eq(new_fingerprint)
    expect(tree.join("a.swift").read).to eq("new")
  ensure
    release_read << true if status_reader&.alive?
    status_reader&.join
    installer&.join
  end
end
