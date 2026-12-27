require "rails_helper"

RSpec.describe Syrus::PluginBootSafety do
  Plugin = Data.define(:name, :directory, :external)

  def plugin(root, name, external: true, body: "one")
    directory = root.join(name)
    directory.mkpath
    directory.join("plugin.rb").write(body)
    Plugin.new(name:, directory:, external:)
  end

  it "implements third_party, recent, and all safe modes against plugin files" do
    Dir.mktmpdir do |directory|
      root = Pathname.new(directory)
      external = plugin(root, "external")
      built_in = plugin(root, "built_in", external: false)
      path = root.join("state.json")

      third_party = described_class.new(path:, env: { "SYRUS_SAFE_MODE" => "third_party" })
      expect(third_party.skip_reason(external)).to include("third_party")
      expect(third_party.skip_reason(built_in)).to be_nil

      recent = described_class.new(path:, env: { "SYRUS_SAFE_MODE" => "recent" })
      recent.mark_good!([ external ])
      expect(recent.skip_reason(external)).to be_nil
      external.directory.join("plugin.rb").write("two")
      expect(recent.skip_reason(external)).to include("changed")

      all = described_class.new(path:, env: { "SYRUS_SAFE_MODE" => "all" })
      expect(all.skip_reason(external)).to include("not required")
      expect(all.skip_reason(built_in)).to include("not required")
    end
  end

  it "quarantines changed external plugins after failed boots within the window and promotes last-good with a fake clock" do
    Dir.mktmpdir do |directory|
      root = Pathname.new(directory)
      current_time = Time.utc(2026, 1, 1)
      env = { "SYRUS_BOOT_FAILURE_LIMIT" => "3", "SYRUS_BOOT_FAILURE_WINDOW_SECONDS" => "600", "SYRUS_BOOT_SUCCESS_AFTER_SECONDS" => "0" }
      ledger = described_class.new(path: root.join("state.json"), env:, clock: -> { current_time })
      candidate = plugin(root, "weather")
      ledger.mark_good!([ candidate ])
      candidate.directory.join("plugin.rb").write("changed")

      3.times do
        attempt_id = ledger.begin_boot!([ candidate ])
        ledger.send(:release_attempt_lease, attempt_id)
        current_time += 1
      end
      expect(ledger.skip_reason(candidate)).to be_nil
      ledger.begin_boot!([ candidate ])
      expect(ledger.skip_reason(candidate)).to include("crash loop")

      ledger.clear!(candidate.name)
      ledger.mark_good!([ candidate ])
      expect(ledger.skip_reason(candidate)).to be_nil
    end
  end

  it "drops failed attempts outside the crash-loop window" do
    Dir.mktmpdir do |directory|
      root = Pathname.new(directory)
      current_time = Time.utc(2026, 1, 1)
      ledger = described_class.new(path: root.join("state.json"), env: { "SYRUS_BOOT_FAILURE_LIMIT" => "1", "SYRUS_BOOT_FAILURE_WINDOW_SECONDS" => "10", "SYRUS_BOOT_SUCCESS_AFTER_SECONDS" => "0" }, clock: -> { current_time })
      candidate = plugin(root, "weather")
      ledger.begin_boot!([ candidate ])
      current_time += 11
      ledger.begin_boot!([ candidate ])
      expect(ledger.skip_reason(candidate)).to be_nil
    end
  end

  # Regression: probing an attempt created its lease file, so every boot
  # re-created the files of attempts that had died, and nothing removed them
  # -- thousands of empty files accumulated on a worker's data root.
  describe "lease files of boots that died" do
    def crash!(ledger_path, attempt_id)
      described_class.attempt_leases.delete([ ledger_path.to_s, attempt_id ]).close
    end

    def lease_files(root) = Dir.glob(root.join("state.json.attempt-*.lock").to_s)

    it "does not re-create a dead attempt's lease while counting failures" do
      Dir.mktmpdir do |directory|
        root = Pathname.new(directory)
        path = root.join("state.json")
        ledger = described_class.new(path:, env: {})
        crashed = ledger.begin_boot!([])
        crash!(path, crashed)
        FileUtils.rm_f(root.join("state.json.attempt-#{crashed}.lock"))

        ledger.begin_boot!([])

        expect(lease_files(root).map { |file| File.basename(file) }).not_to include("state.json.attempt-#{crashed}.lock")
      end
    end

    it "removes leases the ledger no longer records once a boot is good" do
      Dir.mktmpdir do |directory|
        root = Pathname.new(directory)
        path = root.join("state.json")
        current_time = Time.utc(2026, 1, 1)
        ledger = described_class.new(path:, env: { "SYRUS_BOOT_FAILURE_WINDOW_SECONDS" => "10" }, clock: -> { current_time })
        crash!(path, ledger.begin_boot!([]))
        current_time += 11

        ledger.mark_good!([], attempt_id: ledger.begin_boot!([]))

        expect(lease_files(root)).to be_empty
      end
    end

    it "keeps the lease of an attempt that is still booting" do
      Dir.mktmpdir do |directory|
        root = Pathname.new(directory)
        path = root.join("state.json")
        ledger = described_class.new(path:, env: {})
        live = ledger.begin_boot!([])

        ledger.mark_good!([], attempt_id: ledger.begin_boot!([]))

        expect(lease_files(root).map { |file| File.basename(file) }).to eq([ "state.json.attempt-#{live}.lock" ])
      ensure
        described_class.attempt_leases.delete([ path.to_s, live ])&.close
      end
    end
  end

  it "begins a boot before the data-root directory exists" do
    Dir.mktmpdir do |directory|
      root = Pathname.new(directory)
      ledger = described_class.new(path: root.join("missing/data/plugin-boot-safety.json"), env: {})
      candidate = plugin(root, "weather")

      attempt_id = ledger.begin_boot!([ candidate ])

      expect(ledger.path).to be_file
      expect(ledger.path.dirname.join("plugin-boot-safety.json.attempt-#{attempt_id}.lock")).to be_file
    end
  end

  it "preserves same-timestamp overlapping starts when they promote out of start order" do
    Dir.mktmpdir do |directory|
      root = Pathname.new(directory)
      current_time = Time.utc(2026, 1, 1)
      env = { "SYRUS_BOOT_FAILURE_LIMIT" => "1", "SYRUS_BOOT_FAILURE_WINDOW_SECONDS" => "600", "SYRUS_BOOT_SUCCESS_AFTER_SECONDS" => "60" }
      ledger = described_class.new(path: root.join("state.json"), env:, clock: -> { current_time })
      candidate = plugin(root, "weather")
      ledger.mark_good!([ candidate ])
      candidate.directory.join("plugin.rb").write("changed")

      first = ledger.begin_boot!([ candidate ])
      second = ledger.begin_boot!([ candidate ])
      expect(ledger.skip_reason(candidate)).to be_nil

      current_time += 60
      ledger.mark_good!([ candidate ], attempt_id: second)
      state = JSON.parse(root.join("state.json").read)
      expect(state.fetch("attempts").map { |attempt| attempt.fetch("id") }).to eq([ first ])

      third = ledger.begin_boot!([ candidate ])
      ledger.mark_good!([ candidate ], attempt_id: first)
      state = JSON.parse(root.join("state.json").read)
      expect(state.fetch("attempts").map { |attempt| attempt.fetch("id") }).to eq([ third ])
    end
  end

  it "fails open for an invalid safe-mode value" do
    Dir.mktmpdir do |directory|
      root = Pathname.new(directory)
      candidate = plugin(root, "weather")
      ledger = described_class.new(path: root.join("state.json"), env: { "SYRUS_SAFE_MODE" => "typo" })
      expect(described_class::SafeMode).to receive(:warn).with(/Invalid SYRUS_SAFE_MODE/)

      expect(ledger.skip_reason(candidate)).to be_nil
    end
  end

  # Regression: the main-branch grader failed this warning's example in one
  # shard order with "output nothing" -- Kernel#warn is silent while $VERBOSE
  # is nil, so the operator-facing notice depended on global warning state.
  it "reports an invalid safe-mode value even when Ruby warnings are silenced" do
    Dir.mktmpdir do |directory|
      root = Pathname.new(directory)
      candidate = plugin(root, "weather")
      ledger = described_class.new(path: root.join("state.json"), env: { "SYRUS_SAFE_MODE" => "typo" })
      verbose = $VERBOSE
      $VERBOSE = nil

      expect { ledger.skip_reason(candidate) }.to output(/Invalid SYRUS_SAFE_MODE "typo"/).to_stderr
    ensure
      $VERBOSE = verbose
    end
  end

  it "only marks local quarantine as clearable when safe mode and fleet quarantine are absent" do
    Dir.mktmpdir do |directory|
      root = Pathname.new(directory)
      path = root.join("plugin-boot-safety.json")
      local = described_class.new(path:, env: {})
      local.quarantine!("weather")
      expect(local.locally_clearable?("weather")).to be(true)

      safe_mode = described_class.new(path:, env: { "SYRUS_SAFE_MODE" => "recent" })
      expect(safe_mode.locally_clearable?("weather")).to be(false)

      fleet_path = root.join("plugin-sync/fleet-quarantines.json")
      fleet_path.dirname.mkpath
      fleet_path.write(JSON.generate("weather" => "fleet quarantine"))
      expect(local.locally_clearable?("weather")).to be(false)
    end
  end
end
