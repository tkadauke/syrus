require "rails_helper"

RSpec.describe Syrus::SpecSupport::BundledPlugins do
  describe ".restore_test_provider_records" do
    it "enables the plugin records required by the test environment and clears the registry cache" do
      described_class::TEST_ENABLED_PLUGIN_NAMES.each do |plugin_name|
        record = PluginRecord.find_or_create_by!(name: plugin_name)
        updates = { enabled: false }
        updates[:disableable] = true if record.has_attribute?(:disableable)
        record.update_columns(updates)
      end

      Syrus::PluginRegistry.with_plugin_record_cache_ttl(1.hour) do
        expect(Syrus::PluginRegistry.all_plugins).to include(have_attributes(name: "codex_agent", enabled?: false))
        described_class.restore_test_provider_records
        expect(Syrus::PluginRegistry.all_plugins).to include(have_attributes(name: "codex_agent", enabled?: true))
      end

      described_class::TEST_ENABLED_PLUGIN_NAMES.each do |plugin_name|
        expect(PluginRecord.find_by!(name: plugin_name)).to be_enabled
      end
    end

    it "keeps suite-scoped plugins disabled outside their own examples" do
      PluginRecord.find_or_create_by!(name: "operator_briefing").update!(enabled: true, disableable: true)

      described_class.restore_test_provider_records

      expect(PluginRecord.find_by!(name: "operator_briefing")).not_to be_enabled
    end

    # The fast path is the reason this method is not simply the restore loop.
    # It runs around every example in the suite, where the answer is almost
    # always "nothing to do"; confirming that costs one query, while
    # rediscovering it through all_plugins cost about 51ms per example.
    it "skips the restore loop when every required plugin is already enabled" do
      described_class.restore_test_provider_records
      expect(described_class.required_records_already_enabled?).to be(true)

      Syrus::PluginRegistry.with_plugin_record_cache_ttl(1.hour) do
        record = PluginRecord.find_by!(name: "codex_agent")
        record.update_column(:enabled, false)
        expect(Syrus::PluginRegistry.all_plugins).to include(have_attributes(name: record.name, enabled?: false))
        record.update_column(:enabled, true)

        allow(Syrus::PluginRegistry).to receive(:all_plugins).and_call_original
        expect(described_class.restore_test_provider_records).to be(true)
        expect(Syrus::PluginRegistry).not_to have_received(:all_plugins)
        expect(Syrus::PluginRegistry.all_plugins).to include(have_attributes(name: record.name, enabled?: true))
      end
    end

    it "fails open when plugin registry materialization cannot read plugin_records" do
      PluginRecord.find_by!(name: "codex_agent").update_column(:enabled, false)
      allow(Syrus::PluginRegistry).to receive(:all_plugins).and_raise(
        ActiveRecord::StatementInvalid.new("SQLite3::SQLException: no such table: plugin_records")
      )

      expect(described_class.restore_test_provider_records).to be(false)
    end

    it "fails open when provider records cannot be restored" do
      PluginRecord.find_by!(name: "codex_agent").update_column(:enabled, false)
      allow(Syrus::PluginRegistry).to receive(:all_plugins).and_return([])
      allow(PluginRecord).to receive(:find_or_create_by!).and_raise(ActiveRecord::ConnectionNotEstablished)

      expect(described_class.restore_test_provider_records).to be(false)
    end
  end

  describe ".restore_example_plugin_records" do
    it "enables plugins only for examples in their own plugin suite" do
      record = PluginRecord.find_or_create_by!(name: "operator_briefing")
      record.update!(enabled: false, disableable: true)

      plugin_example = Struct.new(:metadata).new({ file_path: "./plugins/operator_briefing/spec/services/generator_spec.rb" })
      described_class.restore_example_plugin_records(plugin_example)
      expect(record.reload).to be_enabled

      record.update!(enabled: false)
      core_example = Struct.new(:metadata).new({ file_path: "./spec/services/work_definitions/registry_spec.rb" })
      described_class.restore_example_plugin_records(core_example)
      expect(record.reload).not_to be_enabled
    end

    it "enables coworkers for core specs that exercise its compatibility surface" do
      record = PluginRecord.find_or_create_by!(name: "coworkers")
      record.update!(enabled: false, disableable: true)
      example = Struct.new(:metadata).new({ file_path: "./spec/services/syrus_yml_spec.rb" })

      described_class.restore_example_plugin_records(example)

      expect(record.reload).to be_enabled
    end
  end

  describe ".sync_installed_effects" do
    # Regression: the harness restored the registry and plugin records before
    # each example but never synced the installer, so installed effects (the
    # coworkers mention-delivery callback on ChatMessage) were whatever an
    # earlier example last synced -- missing after one that reset the registry.
    it "reinstalls effects an earlier example disposed" do
      PluginRecord.find_or_create_by!(name: "coworkers").update!(enabled: true, disableable: true)
      Syrus::PluginRegistry.clear_plugin_record_cache!
      described_class.sync_installed_effects(baseline: true, example_plugin_names: [ "coworkers" ])
      expect(ChatMessage._commit_callbacks.map(&:filter)).to include(:delegate_coworker_mention)

      Syrus::Installer.reset!
      expect(ChatMessage._commit_callbacks.map(&:filter)).not_to include(:delegate_coworker_mention)

      described_class.sync_installed_effects(baseline: true, example_plugin_names: [ "coworkers" ])
      expect(ChatMessage._commit_callbacks.map(&:filter)).to include(:delegate_coworker_mention)
    end

    it "skips the sync while what it installed is still in place for the same plugin state" do
      described_class.sync_installed_effects(baseline: true, example_plugin_names: [ "coworkers" ])
      Syrus::PluginRegistry.bump_generation!

      expect(Syrus::Installer).not_to receive(:sync!)

      expect(described_class.sync_installed_effects(baseline: true, example_plugin_names: [ "coworkers" ])).to be(false)
    end

    it "syncs when the example expects a different plugin state" do
      described_class.sync_installed_effects(baseline: true, example_plugin_names: [ "coworkers" ])

      expect(Syrus::Installer).to receive(:sync!).and_call_original

      expect(described_class.sync_installed_effects(baseline: true, example_plugin_names: [])).to be(true)
    end

    it "always syncs after the plugin records had to be restored" do
      described_class.sync_installed_effects(baseline: false, example_plugin_names: [])

      expect(Syrus::Installer).to receive(:sync!).and_call_original

      expect(described_class.sync_installed_effects(baseline: false, example_plugin_names: [])).to be(true)
    end
  end

  # Defined order on purpose: the second example checks what the first one
  # leaves behind for the next example in the process.
  describe "chat tool parity participants between examples", order: :defined do
    it "memoizes whatever plugin set the registry reports when first asked" do
      Mcp::ChatToolParity.reset!
      allow(Syrus::PluginRegistry).to receive(:all_plugins).and_return([])

      expect(Mcp::ChatToolParity.participants).to eq([])
    end

    it "does not carry an earlier example's participants into the next one" do
      expect(Mcp::ChatToolParity.participants.map(&:context)).to include(:coworker)
    end
  end

  # The snapshot outlives an example. Keeping it saves every example a cold
  # read of plugin_records and the registry generation every answer keyed on
  # it, but only a snapshot read from committed rows may be kept.
  describe "the plugin-record snapshot between examples" do
    it "keeps a snapshot nothing has read again since it was vouched for" do
      Syrus::PluginRegistry.all_plugins
      described_class.trust_plugin_record_snapshot!

      expect { described_class.forget_plugin_records_read_since_trusted }
        .not_to change(Syrus::PluginRegistry, :generation)
    end

    it "drops a snapshot read since, which may hold rows the example's rollback undid" do
      described_class.trust_plugin_record_snapshot!
      record = PluginRecord.find_by!(name: "codex_agent")

      Syrus::PluginRegistry.with_plugin_record_cache_ttl(1.hour) do
        record.update_column(:enabled, false)
        expect(Syrus::PluginRegistry.all_plugins).to include(have_attributes(name: "codex_agent", enabled?: false))
        # What the rollback does to the row, without a commit callback to drop the snapshot.
        record.update_column(:enabled, true)

        described_class.forget_plugin_records_read_since_trusted

        expect(Syrus::PluginRegistry.all_plugins).to include(have_attributes(name: "codex_agent", enabled?: true))
      end
    end

    it "drops a snapshot read during an example that committed its writes" do
      record = PluginRecord.find_by!(name: "codex_agent")

      Syrus::PluginRegistry.with_plugin_record_cache_ttl(1.hour) do
        record.update_column(:enabled, false)
        expect(Syrus::PluginRegistry.all_plugins).to include(have_attributes(name: "codex_agent", enabled?: false))
        described_class.trust_plugin_record_snapshot!
        record.update_column(:enabled, true)

        described_class.distrust_plugin_record_snapshot!
        described_class.forget_plugin_records_read_since_trusted

        expect(Syrus::PluginRegistry.all_plugins).to include(have_attributes(name: "codex_agent", enabled?: true))
      end
    end

    it "counts an example group without transactional tests as one that commits" do
      group = ->(transactional) { Struct.new(:example_group).new(Class.new { define_singleton_method(:use_transactional_tests) { transactional } }) }

      expect(described_class.transactional?(group.call(true))).to be(true)
      expect(described_class.transactional?(group.call(false))).to be(false)
    end
  end

  # The next group's let_it_be builds its records before that group's first
  # example begins, so a snapshot read while a rolled-back example hid the
  # plugin records has to be gone when that example ends.
  describe "a snapshot read during a rolled-back example", order: :defined do
    describe "an example that deletes every plugin record in its transaction" do
      it "finds no chat provider while they are gone" do
        PluginRecord.delete_all
        Syrus::PluginRegistry.clear_plugin_record_cache!

        expect(ChatSession.new(user: Factories.user)).not_to be_valid
      end
    end

    describe "the next group's shared records" do
      let_it_be(:chat) { ChatSession.create!(user: Factories.user) }

      it "are built from the plugin records the rollback restored" do
        expect(chat).to be_persisted
      end
    end
  end

  describe ".with_default_beta_mode" do
    it "loads no settings row around an ordinary example" do
      AppSetting.current.update!(beta_mode_enabled: true)
      example = Struct.new(:metadata).new({ file_path: "./spec/models/job_spec.rb" })
      loaded = []
      subscriber = ActiveSupport::Notifications.subscribe("instantiation.active_record") do |*, payload|
        loaded << payload[:class_name]
      end

      described_class.with_default_beta_mode(example) { nil }

      expect(loaded).not_to include("AppSetting")
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end

    it "does not rewrite the suite default for ordinary core and plugin examples" do
      AppSetting.current.update!(beta_mode_enabled: true)
      example = Struct.new(:metadata).new({ file_path: "./plugins/codex_agent/spec/models/provider_spec.rb" })

      expect(AppSetting.current).not_to receive(:update!)

      described_class.with_default_beta_mode(example) do
        expect(AppSetting.current).to be_beta_mode_enabled
      end
    end

    it "sets the non-beta default for specs that test it" do
      AppSetting.current.update!(beta_mode_enabled: true)
      example = Struct.new(:metadata).new({ file_path: "./spec/models/feature_spec.rb" })

      described_class.with_default_beta_mode(example) do
        expect(AppSetting.current).not_to be_beta_mode_enabled
      end
    end

    it "writes the flag once for a run of examples of one policy, and again for the next policy" do
      AppSetting.current.update!(beta_mode_enabled: true)
      default_policy = Struct.new(:metadata).new({ file_path: "./spec/formal/enablement_read_conformance_spec.rb", reset_plugin_registry: true })
      ordinary = Struct.new(:metadata).new({ file_path: "./spec/models/job_spec.rb" })
      writes = 0
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        writes += 1 if payload[:sql].match?(/\AUPDATE "app_settings"/)
      end

      seen = [ default_policy, default_policy, default_policy, ordinary ].map do |example|
        described_class.with_default_beta_mode(example) { AppSetting.current.reload.beta_mode_enabled? }
      end

      expect(seen).to eq([ false, false, false, true ])
      expect(writes).to eq(2)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end
  end

  # The hook used to swallow a failed beta-mode update silently. On CI the
  # examples that need the default then failed with "requires beta mode",
  # far from the cause and with nothing naming it.
  it "reports why it could not set beta mode instead of failing silently" do
    example = Struct.new(:metadata).new({ file_path: "./spec/models/feature_spec.rb" })
    AppSetting.with_current_cache do
      AppSetting.current.update!(beta_mode_enabled: true)
      # Give this failure a unique signature so warning deduplication stays local.
      error = ActiveRecord::StatementInvalid.new("write failed #{SecureRandom.uuid}")
      allow(AppSetting.current).to receive(:update!).and_call_original
      allow(AppSetting.current).to receive(:update!).with(beta_mode_enabled: false).and_raise(error)

      expect { described_class.with_default_beta_mode(example) { nil } }
        .to output(%r{\[bundled_plugins\] could not set beta mode for \./spec/models/feature_spec\.rb: ActiveRecord::StatementInvalid}).to_stderr
    end
  end

  it "reports a flag it cannot read, and still runs the example" do
    example = Struct.new(:metadata).new({ file_path: "./spec/models/feature_spec.rb" })
    error = ActiveRecord::StatementInvalid.new("read failed #{SecureRandom.uuid}")
    allow(AppSetting).to receive(:where).and_call_original
    allow(AppSetting).to receive(:where).with(singleton_key: AppSetting::SINGLETON_KEY).and_raise(error)
    ran = false

    expect { described_class.with_default_beta_mode(example) { ran = true } }
      .to output(%r{could not set beta mode for \./spec/models/feature_spec\.rb: Syrus::PluginRegistry::EnablementUnavailable}).to_stderr
    expect(ran).to be(true)
  end

  describe ".establish_default_beta_mode" do
    it "establishes the common suite baseline once" do
      AppSetting.current.update!(beta_mode_enabled: false)

      described_class.establish_default_beta_mode

      expect(AppSetting.current).to be_beta_mode_enabled
    end
  end
end
