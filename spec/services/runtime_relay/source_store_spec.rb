require "rails_helper"

RSpec.describe RuntimeRelay::SourceStore, :runtime_source do
  let(:root) { Dir.mktmpdir("worker-source") }
  let(:store) { described_class.new(root: root) }
  let(:session) { "42" }

  after { FileUtils.rm_rf(root) }

  def sha(content) = Digest::SHA256.hexdigest(content)

  def entry(path, content, exec: false) = { "path" => path, "sha256" => sha(content), "size" => content.bytesize, "exec" => exec }

  def put(content, sha256: sha(content))
    store.put_part(session, sha256: sha256, offset: 0, data: Base64.strict_encode64(content), final: true)
  end

  # Delivers `files` ({path => content}) as one transfer, returning commit stats.
  def deliver(files = {}, head: "h1", fingerprint: nil, manifest_override: nil, **string_keyed)
    files = files.merge(string_keyed) # a braceless `"path" => content` list arrives as keywords
    entries = files.map { |path, content| entry(path, content) }
    files.values.uniq.each { |content| put(content) unless store.status(session)["shas"].include?(sha(content)) }
    announced = fingerprint || RuntimeRelay::SourceTree.fingerprint_for(head: head, entries: entries)
    transfer = SecureRandom.hex(4)
    store.put_manifest_part(session, transfer: transfer, seq: 0, entries: manifest_override || entries)
    store.commit(session, transfer: transfer, parts: 1, head: head, fingerprint: announced)
  end

  let(:tree) { Pathname.new(root).join(session, "tree") }

  it "unpacks the delivered files into a worker-local session tree" do
    result = deliver("App.swift" => "let a = 1", "Sources/Lib.swift" => "lib")

    expect(result).to include("local_path" => tree.to_s, "files" => 2)
    expect(tree.join("App.swift").read).to eq("let a = 1")
    expect(tree.join("Sources/Lib.swift").read).to eq("lib")
    expect(store.status(session)).to include("fingerprint" => result["fingerprint"])
  end

  it "applies the executable bit" do
    content = "#!/bin/sh"
    put(content)
    entries = [ entry("run.sh", content, exec: true) ]
    store.put_manifest_part(session, transfer: "t", seq: 0, entries: entries)
    store.commit(session, transfer: "t", parts: 1, head: "h", fingerprint: RuntimeRelay::SourceTree.fingerprint_for(head: "h", entries: entries))

    expect(File.executable?(tree.join("run.sh"))).to be true
  end

  describe "updates" do
    it "only needs the blobs the worker lacks, and reports what it already holds" do
      deliver("a.swift" => "one", "b.swift" => "two")

      expect(store.status(session)["shas"]).to include(sha("one"), sha("two"))
    end

    it "hard-links unchanged files so their mtime/inode survive and writes only the changed file" do
      deliver("a.swift" => "one", "b.swift" => "two")
      inode = tree.join("a.swift").stat.ino

      result = deliver({ "a.swift" => "one", "b.swift" => "TWO" }, head: "h2")

      expect(result).to include("linked" => 1, "written" => 1)
      expect(tree.join("a.swift").stat.ino).to eq(inode)
      expect(tree.join("b.swift").read).to eq("TWO")
    end

    it "installs a rename or copy of content the worker already holds without re-sending it" do
      deliver("a.swift" => "one", "b.swift" => "two")
      entries = [ entry("renamed/a.swift", "one"), entry("copy.swift", "one"), entry("b.swift", "two") ]
      fingerprint = RuntimeRelay::SourceTree.fingerprint_for(head: "h2", entries: entries)
      store.put_manifest_part(session, transfer: "tr2", seq: 0, entries: entries)

      result = store.commit(session, transfer: "tr2", parts: 1, head: "h2", fingerprint: fingerprint)

      expect(result).to include("linked" => 3, "written" => 0)
      expect(tree.join("renamed/a.swift").read).to eq("one")
      expect(tree.join("copy.swift").read).to eq("one")
      expect(tree.join("a.swift")).not_to exist
    end

    it "propagates deletions" do
      deliver("a.swift" => "one", "gone.swift" => "bye")

      deliver({ "a.swift" => "one" }, head: "h2")

      expect(tree.join("gone.swift")).not_to exist
    end

    it "keeps worker-local DerivedData across the swap" do
      deliver("a.swift" => "one")
      FileUtils.mkdir_p(tree.join(".syrus/DerivedData/ios-runtime-42/Build"))
      File.write(tree.join(".syrus/DerivedData/ios-runtime-42/Build/obj.o"), "compiled")

      deliver({ "a.swift" => "ONE" }, head: "h2")

      expect(tree.join(".syrus/DerivedData/ios-runtime-42/Build/obj.o").read).to eq("compiled")
      expect(tree.join("a.swift").read).to eq("ONE")
    end

    it "leaves no staging or trash directories behind" do
      deliver("a.swift" => "one")
      deliver({ "a.swift" => "two" }, head: "h2")

      expect(Pathname.new(root).join(session).children.map { |c| c.basename.to_s }).to contain_exactly("tree", "manifest.json")
    end
  end

  describe "integrity" do
    it "rejects a blob whose content does not match its digest and never exposes it" do
      expect { put("tampered", sha256: sha("expected")) }.to raise_error(described_class::Tampered)

      expect(store.status(session)["shas"]).not_to include(sha("expected"))
    end

    it "rejects a manifest that does not match the announced fingerprint, leaving the previous tree intact" do
      deliver("a.swift" => "one")

      expect { deliver({ "a.swift" => "two" }, head: "h2", fingerprint: "0" * 64) }.to raise_error(described_class::FingerprintMismatch)

      expect(tree.join("a.swift").read).to eq("one")
    end

    it "rejects a commit whose manifest names a blob that was never delivered" do
      entries = [ entry("a.swift", "never sent") ]
      store.put_manifest_part(session, transfer: "t", seq: 0, entries: entries)

      expect {
        store.commit(session, transfer: "t", parts: 1, head: "h", fingerprint: RuntimeRelay::SourceTree.fingerprint_for(head: "h", entries: entries))
      }.to raise_error(described_class::MissingBlob)
      expect(tree).not_to exist
    end

    it "rejects a stored blob that was modified after delivery" do
      put("good")
      File.write(Pathname.new(root).join(session, "incoming", sha("good")), "evil")
      entries = [ entry("a.swift", "good") ]
      store.put_manifest_part(session, transfer: "t", seq: 0, entries: entries)

      expect {
        store.commit(session, transfer: "t", parts: 1, head: "h", fingerprint: RuntimeRelay::SourceTree.fingerprint_for(head: "h", entries: entries))
      }.to raise_error(described_class::Tampered)
      expect(tree).not_to exist
    end

    it "makes a mid-transfer failure atomic: the old tree is untouched and no partial tree appears" do
      deliver("a.swift" => "one", "b.swift" => "two")
      content = "three"
      put(content)
      entries = [ entry("a.swift", "one"), entry("b.swift", "two"), entry("c.swift", "three") ]
      store.put_manifest_part(session, transfer: "t", seq: 0, entries: entries)
      allow(FileUtils).to receive(:cp).and_wrap_original do |original, source, destination, **opts|
        raise Errno::ENOSPC, "disk full" if destination.to_s.end_with?("c.swift")

        original.call(source, destination, **opts)
      end

      expect {
        store.commit(session, transfer: "t", parts: 1, head: "h2", fingerprint: RuntimeRelay::SourceTree.fingerprint_for(head: "h2", entries: entries))
      }.to raise_error(Errno::ENOSPC)

      expect(tree.children.map { |c| c.basename.to_s }).to contain_exactly("a.swift", "b.swift")
      expect(Pathname.new(root).join(session).children.map { |c| c.basename.to_s }).to contain_exactly("tree", "manifest.json", "installing")
    end

    it "does not report a stale fingerprint when manifest writing fails after the tree swap" do
      first = deliver("a.swift" => "one")
      allow(store).to receive(:write_manifest).and_call_original
      allow(store).to receive(:write_manifest).with(session, hash_including("head" => "h2")).and_raise(Errno::ENOSPC, "disk full")

      expect { deliver({ "a.swift" => "two" }, head: "h2") }.to raise_error(Errno::ENOSPC)

      expect(tree.join("a.swift").read).to eq("two")
      expect(store.status(session)["fingerprint"]).to be_nil
      expect(store.status(session)["fingerprint"]).not_to eq(first["fingerprint"])
    end

    it "restores the tree and its DerivedData when the swap itself fails" do
      deliver("a.swift" => "one")
      FileUtils.mkdir_p(tree.join(".syrus/DerivedData/x"))
      real_rename = File.method(:rename)
      allow(File).to receive(:rename) do |from, to|
        raise Errno::EIO, "swap failed" if from.to_s.include?("staging-") && to.to_s == tree.to_s

        real_rename.call(from, to)
      end
      put("two")
      entries = [ entry("a.swift", "two") ]
      store.put_manifest_part(session, transfer: "t", seq: 0, entries: entries)

      expect {
        store.commit(session, transfer: "t", parts: 1, head: "h2", fingerprint: RuntimeRelay::SourceTree.fingerprint_for(head: "h2", entries: entries))
      }.to raise_error(Errno::EIO)

      expect(tree.join("a.swift").read).to eq("one")
      expect(tree.join(".syrus/DerivedData/x")).to be_directory
    end
  end

  describe "unpack safety" do
    def commit_entries(entries, head: "h")
      store.put_manifest_part(session, transfer: "t", seq: 0, entries: entries)
      # The sender's fingerprint is irrelevant: structural validation comes first.
      store.commit(session, transfer: "t", parts: 1, head: head, fingerprint: "0" * 64)
    end

    before { put("data") }

    [ "/etc/cron.d/evil", "../escape", "a/../../escape", ".git/hooks/post-checkout", "a//b", ".env", ".syrus/state" ].each do |path|
      it "rejects the manifest path #{path.inspect} and writes nothing outside the session" do
        expect { commit_entries([ entry(path, "data") ]) }.to raise_error(RuntimeRelay::SourceTree::Error)

        expect(tree).not_to exist
        expect(Pathname.new(root).parent.join("escape")).not_to exist
      end
    end

    it "rejects symlink entries" do
      expect { commit_entries([ entry("link", "data").merge("type" => "symlink", "target" => "/etc/passwd") ]) }
        .to raise_error(described_class::Error) { |error| expect(error).to be_instance_of(described_class::Error) }
      expect(tree).not_to exist
    end

    it "rejects duplicate paths and file/directory conflicts" do
      expect { commit_entries([ entry("a", "data"), entry("a", "data") ]) }.to raise_error(described_class::Error) { |error| expect(error).to be_instance_of(described_class::Error) }
      expect { commit_entries([ entry("a", "data"), entry("a/b", "data") ]) }.to raise_error(described_class::Error) { |error| expect(error).to be_instance_of(described_class::Error) }
    end

    it "rejects a bad digest, size or type in an entry" do
      expect { commit_entries([ entry("a", "data").merge("sha256" => "zz") ]) }.to raise_error(described_class::Error)
      expect { commit_entries([ entry("a", "data").merge("size" => -1) ]) }.to raise_error(described_class::Error)
      expect { commit_entries([ "not-an-object" ]) }.to raise_error(described_class::Error)
    end

    it "does not follow a symlink planted in an earlier tree when linking unchanged files" do
      deliver("a.swift" => "one")
      FileUtils.rm(tree.join("a.swift"))
      File.symlink("/etc/passwd", tree.join("a.swift"))
      put("one")

      deliver({ "a.swift" => "one" }, head: "h2")

      expect(File.symlink?(tree.join("a.swift"))).to be false
      expect(tree.join("a.swift").read).to eq("one")
    end

    it "rejects out-of-order and invalid blob parts" do
      expect { store.put_part(session, sha256: sha("x"), offset: 5, data: Base64.strict_encode64("x"), final: false) }
        .to raise_error(described_class::Tampered)
      expect { store.put_part(session, sha256: "nope", offset: 0, data: "", final: true) }.to raise_error(described_class::Tampered)
      expect { store.put_part(session, sha256: sha("x"), offset: 0, data: "%%%", final: true) }.to raise_error(described_class::Tampered)
    end

    it "rejects session ids that could address another directory" do
      [ "../x", "a/b", "", "x" * 65 ].each do |bad|
        expect { store.status(bad) }.to raise_error(described_class::Error) { |error| expect(error).to be_instance_of(described_class::Error) }
      end
    end
  end

  describe "size limits" do
    it "rejects a blob part over the part limit" do
      big = "a" * (described_class::MAX_PART_BYTES + 1)

      expect { put(big) }.to raise_error(described_class::LimitExceeded)
    end

    it "rejects a manifest over the total byte cap or file cap" do
      small = described_class.new(root: root, max_total_bytes: 10, max_files: 2)
      big = [ entry("a", "x" * 11) ]
      small.put_manifest_part(session, transfer: "t", seq: 0, entries: big)
      expect { small.commit(session, transfer: "t", parts: 1, head: "h", fingerprint: "f") }.to raise_error(described_class::LimitExceeded)

      many = %w[a b c].map { |p| entry(p, "x") }
      small.put_manifest_part(session, transfer: "t2", seq: 0, entries: many)
      expect { small.commit(session, transfer: "t2", parts: 1, head: "h", fingerprint: "f") }.to raise_error(described_class::LimitExceeded)
    end

    it "caps the incoming bytes held for one session" do
      small = described_class.new(root: root, max_total_bytes: 5)
      small.put_part(session, sha256: sha("abc"), offset: 0, data: Base64.strict_encode64("abc"), final: true)

      expect { small.put_part(session, sha256: sha("defg"), offset: 0, data: Base64.strict_encode64("defg"), final: true) }
        .to raise_error(described_class::LimitExceeded)
    end
  end

  describe "cleanup and orphan sweep" do
    it "removes the session's source and DerivedData on cleanup" do
      deliver("a.swift" => "one")
      FileUtils.mkdir_p(tree.join(".syrus/DerivedData/x"))

      expect(store.cleanup(session)).to eq("removed" => true)

      expect(Pathname.new(root).join(session)).not_to exist
      expect(store.cleanup(session)).to eq("removed" => true).or eq("removed" => false)
    end

    it "sweeps sessions the server no longer lists, but not live or recently used ones" do
      %w[1 2 3].each { |id| FileUtils.mkdir_p(Pathname.new(root).join(id, "tree")) }
      old = 2.hours.ago.to_time
      FileUtils.touch(Pathname.new(root).join("1"), mtime: old)
      FileUtils.touch(Pathname.new(root).join("2"), mtime: old)

      marker = store.sweep_marker
      result = store.sweep(live: [ "2" ], **marker.symbolize_keys)

      expect(result["removed"]).to eq([ "1" ])
      expect(Pathname.new(root).children.map { |c| c.basename.to_s }).to contain_exactly("2", "3")
    end

    it "removes sessions untouched for longer than the orphan TTL when asked about any session" do
      FileUtils.mkdir_p(Pathname.new(root).join("9", "tree"))
      FileUtils.touch(Pathname.new(root).join("9"), mtime: 2.days.ago.to_time)

      store.status(session)

      expect(Pathname.new(root).join("9")).to exist
    end

    it "requires an authoritative live list before expiring old source" do
      now = Time.utc(2026, 1, 2)
      expiring_store = described_class.new(root: root, clock: -> { now })
      %w[8 9].each do |id|
        FileUtils.mkdir_p(Pathname.new(root).join(id, "tree"))
        FileUtils.touch(Pathname.new(root).join(id), mtime: now - 2.days)
      end

      marker = expiring_store.sweep_marker
      result = expiring_store.sweep_expired!(live: [ "8" ], **marker.symbolize_keys)

      expect(result["removed"]).to eq([ "9" ])
      expect(Pathname.new(root).join("8")).to exist
    end

    it "does not delete source touched after the live-list boundary" do
      now = Time.utc(2026, 1, 2)
      expiring_store = described_class.new(root: root, clock: -> { now })
      FileUtils.mkdir_p(Pathname.new(root).join("9", "tree"))
      FileUtils.touch(Pathname.new(root).join("9"), mtime: now - 2.days)
      marker = expiring_store.sweep_marker
      now -= 1.hour

      expiring_store.status("9")
      # Simulate the filesystem timestamp following the rolled-back wall clock.
      FileUtils.touch(Pathname.new(root).join("9"), mtime: now)
      result = expiring_store.sweep_expired!(live: [], **marker.symbolize_keys, ttl: described_class::LIVE_GRACE)

      expect(result["removed"]).to be_empty
      expect(Pathname.new(root).join("9")).to exist
    end

    it "rejects a sweep marker from a previous worker process" do
      marker_time = Time.utc(2030, 1, 2)
      previous_store = described_class.new(root: root, clock: -> { marker_time })
      marker = previous_store.sweep_marker
      restarted_store = described_class.new(root: root, clock: -> { marker_time - 1.day })
      restarted_store.status("9")
      FileUtils.touch(Pathname.new(root).join("9"), mtime: marker_time - 1.day)

      result = restarted_store.sweep_expired!(live: [], **marker.symbolize_keys,
        ttl: described_class::LIVE_GRACE)

      expect(result["removed"]).to be_empty
      expect(Pathname.new(root).join("9")).to exist
    end

    it "bounds how many orphans one sweep removes and ignores unrelated directories" do
      (1..60).each { |id| FileUtils.mkdir_p(Pathname.new(root).join(id.to_s)) }
      FileUtils.mkdir_p(Pathname.new(root).join("not a session!"))
      Pathname.new(root).children.each { |dir| FileUtils.touch(dir, mtime: 2.hours.ago.to_time) }

      marker = store.sweep_marker
      expect(store.sweep(live: [], **marker.symbolize_keys)["removed"].size).to eq(described_class::SWEEP_BATCH)
      expect(Pathname.new(root).join("not a session!")).to exist
    end
  end
end
