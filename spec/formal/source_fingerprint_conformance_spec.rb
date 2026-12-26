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
end
