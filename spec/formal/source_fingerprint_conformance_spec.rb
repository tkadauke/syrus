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
    installer_events = Queue.new
    status_reader = nil
    allow(store).to receive(:read_manifest).and_wrap_original do |original, *args|
      result = original.call(*args)
      if Thread.current[:reading_status]
        reading << true
        release_read.pop
      end
      result
    end
    reader_mutex = nil
    allow(store).to receive(:session_mutex).and_wrap_original do |original, *args|
      mutex = original.call(*args)
      reader_mutex = mutex if Thread.current[:reading_status]
      mutex
    end
    allow(store).to receive(:swap!).and_wrap_original do |original, *args|
      installer_events << (reader_mutex.owned? ? :swap : :unlocked_swap)
      original.call(*args)
    end

    status_reader = Thread.new do
      Thread.current[:reading_status] = true
      store.status(session)["fingerprint"]
    end
    expect(reading.pop(timeout: 60)).to be(true), "status reader did not reach the manifest"
    # Probe acquisition only when the installer enters synchronize. Looking
    # up the mutex alone must never release the paused reader.
    allow(reader_mutex).to receive(:synchronize).and_wrap_original do |original, &block|
      next original.call(&block) unless Thread.current[:installing]

      if reader_mutex.try_lock
        reader_mutex.unlock
        installer_events << :uncontended
      else
        installer_events << :contended
      end
      original.call(&block)
    end
    installer = Thread.new do
      Thread.current[:installing] = true
      store.commit(session, transfer: "new-head", parts: 1, head: "new-head", fingerprint: new_fingerprint)
    ensure
      installer_events.close
    end

    expect(installer_events.pop(timeout: 60)).to eq(:contended), "installer did not wait for the manifest reader"
    release_read << true
    expect(status_reader.value).to eq(old_fingerprint)
    expect(installer_events.pop(timeout: 60)).to eq(:swap), "installer must hold the reader's lock during the tree swap"
    installer.value
    expect(store.status(session)["fingerprint"]).to eq(new_fingerprint)
    expect(tree.join("a.swift").read).to eq("new")
  ensure
    release_read << true if status_reader&.alive?
    status_reader&.join
    installer&.join
  end
end
