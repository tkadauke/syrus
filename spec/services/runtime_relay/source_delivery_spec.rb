require "rails_helper"

RSpec.describe RuntimeRelay::SourceDelivery, :runtime_source do
  let!(:repo) { make_repo("App.swift" => "let a = 1", "Lib/Lib.swift" => "lib", ".gitignore" => "ignored.txt\n") }
  let(:worker_root) { Dir.mktmpdir("worker-source") }
  let(:handler) { RuntimeRelay::SourceHandler.new(store: RuntimeRelay::SourceStore.new(root: worker_root)) }
  let(:relay) { RuntimeSourceHelpers::FakeWorkerRelay.new(handler) }
  let(:tree) { Pathname.new(worker_root).join("7", "tree") }

  after { FileUtils.rm_rf([ repo, worker_root ]) }

  def deliver(**options)
    described_class.ensure!(worker_key: "mac-1", session: 7, workspace_path: repo, relay: relay, **options)
  end

  def worker_files = tree.glob("**/*", File::FNM_DOTMATCH).select(&:file?).map { |f| f.relative_path_from(tree).to_s }.sort

  it "delivers the working tree and returns the worker-local path" do
    result = deliver

    expect(result.local_path).to eq(tree.to_s)
    expect(result).to have_attributes(unchanged: false, files: 3, sent_blobs: 3)
    expect(tree.join("App.swift").read).to eq("let a = 1")
    expect(relay.calls.map { |c| c[:handler] }.uniq).to eq([ "runtime_source" ])
    expect(relay.calls.map { |c| c[:session] }.uniq).to eq([ "7" ])
  end

  it "ships dirty and untracked files, not ignored ones, and never secrets or agent state" do
    write_file(repo, "App.swift", "let a = 2")
    write_file(repo, "Untracked.swift", "new")
    write_file(repo, "ignored.txt", "nope")
    write_file(repo, ".env", "SECRET=1")
    write_file(repo, ".syrus/DerivedData/junk", "junk")
    write_file(repo, ".claude/settings.json", "{}")

    deliver

    expect(worker_files).to eq([ ".gitignore", "App.swift", "Lib/Lib.swift", "Untracked.swift" ])
    expect(tree.join("App.swift").read).to eq("let a = 2")
  end

  it "never sends external bytes when a listed file is swapped for a symlink during delivery" do
    secret = Tempfile.new("outside-secret").tap { |f| f.write("TOP SECRET"); f.flush }
    tree_scan = RuntimeRelay::SourceTree.build(repo)
    File.delete(File.join(repo, "App.swift"))
    File.symlink(secret.path, File.join(repo, "App.swift"))

    expect { described_class.ensure!(worker_key: "mac-1", session: 7, workspace_path: repo, relay: relay, tree: tree_scan) }
      .to raise_error(described_class::SourceChanged)
    sent = relay.calls.map { |c| c[:params].to_s }.join
    expect(sent).not_to include(Base64.strict_encode64("TOP SECRET"))
  ensure
    secret&.close!
  end

  it "propagates deletions" do
    deliver
    File.delete(File.join(repo, "Lib/Lib.swift"))

    deliver

    expect(tree.join("Lib/Lib.swift")).not_to exist
    expect(tree.join("App.swift")).to exist
  end

  it "does nothing when the worker already holds the same fingerprint" do
    first = deliver
    relay.calls.clear

    again = deliver

    expect(again).to have_attributes(unchanged: true, fingerprint: first.fingerprint, sent_bytes: 0, sent_blobs: 0)
    expect(relay.methods_called).to eq([ "status" ])
  end

  it "changes the fingerprint on a one-byte edit and re-sends only the changed blob" do
    first = deliver
    write_file(repo, "App.swift", "let a = 2")
    relay.calls.clear

    second = deliver

    expect(second.fingerprint).not_to eq(first.fingerprint)
    expect(second).to have_attributes(sent_blobs: 1, sent_bytes: "let a = 2".bytesize)
    expect(relay.methods_called.count("put_part")).to eq(1)
  end

  it "keeps worker-local DerivedData across updates" do
    deliver
    FileUtils.mkdir_p(tree.join(".syrus/DerivedData/ios-runtime-7"))
    File.write(tree.join(".syrus/DerivedData/ios-runtime-7/obj"), "compiled")
    write_file(repo, "App.swift", "let a = 2")

    deliver

    expect(tree.join(".syrus/DerivedData/ios-runtime-7/obj").read).to eq("compiled")
  end

  it "splits large files and large manifests across bounded RPCs" do
    stub_const("RuntimeRelay::SourceStore::MAX_PART_BYTES", 16)
    stub_const("RuntimeRelay::SourceDelivery::MANIFEST_PART_BYTES", 300)
    write_file(repo, "Big.swift", "x" * 100)
    20.times { |i| write_file(repo, "gen/File#{i}.swift", "content #{i}") }

    deliver

    expect(tree.join("Big.swift").read).to eq("x" * 100)
    expect(tree.join("gen/File19.swift").read).to eq("content 19")
    expect(relay.methods_called.count("put_manifest_part")).to be > 1
    expect(relay.calls.select { |c| c[:method] == "put_part" }.map { |c| Base64.strict_decode64(c[:params][:data]).bytesize }.max).to be <= 16
  end

  it "sends every RPC within the params size bound" do
    write_file(repo, "Big.swift", "y" * (RuntimeRelay::SourceStore::MAX_PART_BYTES * 2 + 5))
    30.times { |i| write_file(repo, "gen/F#{i}.swift", "c#{i}") }

    deliver

    sizes = relay.calls.map { |c| JSON.generate(c[:params].deep_stringify_keys).bytesize }
    expect(sizes.max).to be < RuntimeRelay::MAX_RPC_PARAMS_BYTES
  end

  describe "limits" do
    it "refuses a tree over the size cap before sending anything" do
      stub_const("RuntimeRelay::SourceTree::MAX_TOTAL_BYTES", 10)

      expect { deliver }.to raise_error(RuntimeRelay::SourceDelivery::TooLarge)
      expect(relay.calls).to be_empty
    end

    it "gives up with DeadlineExceeded once the delivery deadline passes, leaving no partial tree" do
      now = 0.0
      clock = -> { now }
      delivery = described_class.new(worker_key: "mac-1", session: 7, deadline: 5, relay: relay, clock: clock)
      relay.before_call = ->(method, _params) { now += 3 if method == "put_part" }

      expect { delivery.ensure!(repo) }.to raise_error(RuntimeRelay::DeadlineExceeded)

      expect(tree).not_to exist
    end

    it "bounds each RPC by the remaining delivery time" do
      deliver(deadline: 20)

      expect(relay.calls.map { |c| c[:deadline] }.max).to be <= described_class::CALL_DEADLINE
      expect(relay.calls.first[:deadline]).to be <= 20
    end

    it "surfaces a disconnected worker" do
      relay.connected = false

      expect { deliver }.to raise_error(RuntimeRelay::Disconnected)
    end
  end

  describe "integrity" do
    it "rejects content tampered with in transit and keeps the previous tree" do
      deliver
      write_file(repo, "App.swift", "let a = 2")
      relay.before_call = lambda do |method, params|
        params[:data] = Base64.strict_encode64("evil") if method == "put_part"
      end

      expect { deliver }.to raise_error(RuntimeRelay::RemoteError) { |e| expect(e.code).to eq("source_tampered") }

      expect(tree.join("App.swift").read).to eq("let a = 1")
    end

    it "rejects a fingerprint that does not match the manifest" do
      relay.before_call = ->(method, params) { params[:fingerprint] = "f" * 64 if method == "commit" }

      expect { deliver }.to raise_error(RuntimeRelay::RemoteError) { |e| expect(e.code).to eq("fingerprint_mismatch") }

      expect(tree).not_to exist
    end

    it "rejects a manifest that was altered after the blobs were sent" do
      relay.before_call = lambda do |method, params|
        params[:entries].first["sha256"] = "a" * 64 if method == "put_manifest_part"
      end

      expect { deliver }.to raise_error(RuntimeRelay::RemoteError)
      expect(tree).not_to exist
    end

    it "rejects path traversal smuggled into the manifest" do
      relay.before_call = lambda do |method, params|
        params[:entries].first["path"] = "../../outside.swift" if method == "put_manifest_part"
      end

      expect { deliver }.to raise_error(RuntimeRelay::RemoteError)
      expect(Pathname.new(worker_root).parent.join("outside.swift")).not_to exist
      expect(tree).not_to exist
    end

    it "detects a file that changes while it is being sent" do
      raced = false
      relay.before_call = lambda do |method, _params|
        next unless method == "put_part" && !raced

        raced = true
        write_file(repo, "App.swift", "changed!!!")
      end

      # The first blob already went out under its old digest; whichever end
      # notices first (sender digest check or worker digest check) must stop.
      expect { deliver }.to raise_error(StandardError)
      expect(tree).not_to exist
    end

    it "leaves the previous tree intact when the transfer fails midway" do
      deliver
      write_file(repo, "App.swift", "let a = 2")
      write_file(repo, "More.swift", "more")
      sent = 0
      relay.before_call = ->(method, _p) { raise RuntimeRelay::Disconnected, "connection dropped" if method == "put_part" && (sent += 1) == 2 }

      expect { deliver }.to raise_error(RuntimeRelay::Disconnected)

      expect(tree.join("App.swift").read).to eq("let a = 1")
      expect(tree.join("More.swift")).not_to exist
      expect(deliver).to have_attributes(unchanged: false) # a retry completes from what already arrived
      expect(tree.join("More.swift").read).to eq("more")
    end

    it "resumes an interrupted blob from the stored offset and commits it" do
      stub_const("RuntimeRelay::SourceStore::MAX_PART_BYTES", 16)
      content = "0123456789abcdef" * 3
      write_file(repo, "Big.swift", content)
      content_sha = Digest::SHA256.hexdigest(content)
      sent = 0
      relay.before_call = lambda do |method, params|
        next unless method == "put_part" && params[:sha256] == content_sha

        raise RuntimeRelay::Disconnected, "connection dropped" if (sent += 1) == 2
      end

      expect { deliver }.to raise_error(RuntimeRelay::Disconnected)

      relay.before_call = nil
      relay.calls.clear
      result = deliver

      big_parts = relay.calls.select { |call| call[:method] == "put_part" && call[:params][:sha256] == content_sha }
      expect(big_parts.first[:params][:offset]).to eq(16)
      expect(result.fingerprint).to eq(RuntimeRelay::SourceTree.build(repo).fingerprint)
      expect(tree.join("Big.swift").read).to eq(content)
    end
  end

  describe ".release!" do
    it "removes the worker-local source and DerivedData" do
      deliver
      FileUtils.mkdir_p(tree.join(".syrus/DerivedData/x"))

      expect(described_class.release!(worker_key: "mac-1", session: 7, relay: relay)).to be true

      expect(Pathname.new(worker_root).join("7")).not_to exist
    end

    it "returns false instead of raising when the worker is unreachable" do
      deliver
      relay.connected = false

      expect(described_class.release!(worker_key: "mac-1", session: 7, relay: relay)).to be false
    end
  end

  describe ".sweep!" do
    it "asks the worker to drop sessions this server does not consider active on it" do
      user = Factories.user
      repository = Factories.repository(user: user)
      live = RuntimeSession.create!(repository: repository, workspace_ref: repo, provider_key: "x", display_name: "x", state: "running",
        metadata: { "relay_worker_key" => "mac-1" })
      [ live.id.to_s, "orphan" ].each { |id| FileUtils.mkdir_p(Pathname.new(worker_root).join(id, "tree")) }
      Pathname.new(worker_root).children.each { |dir| FileUtils.touch(dir, mtime: 2.hours.ago.to_time) }

      result = described_class.sweep!(worker_key: "mac-1", relay: relay)

      expect(result["removed"]).to eq([ "orphan" ])
      expect(Pathname.new(worker_root).join(live.id.to_s)).to exist
      expect(relay.methods_called.last(2)).to eq(%w[sweep_marker sweep])
    end

    it "swallows an unreachable worker" do
      relay.connected = false

      expect(described_class.sweep!(worker_key: "mac-1", relay: relay)).to be_nil
    end
  end

  describe RuntimeRelay::SourceHandler do
    it "rejects unknown methods and calls without a session" do
      expect { handler.call("rm_rf", {}, RuntimeSourceHelpers::Context.new("1")) }
        .to raise_error(RuntimeRelay::RemoteError) { |e| expect(e.code).to eq("unknown_method") }
      expect { handler.call("status", {}, RuntimeSourceHelpers::Context.new("")) }
        .to raise_error(RuntimeRelay::RemoteError) { |e| expect(e.code).to eq("invalid_request") }
    end

    it "is registered for the daemon through the handler registry contract" do
      expect(described_class::HANDLER_KEY).to match(RuntimeRelay::Protocol::KEY_PATTERN)
      expect(described_class.shared).to respond_to(:call)
    end
  end
end
