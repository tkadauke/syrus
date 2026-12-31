require "rails_helper"

RSpec.describe AppSetting, :reset_plugin_registry do
  def reset_app_settings!
    Thread.current[:syrus_app_setting_current] = nil
    AppSetting.connection.execute("DELETE FROM app_settings")
    AppSetting.connection.clear_query_cache
  end

  it ".current returns the singleton row" do
    reset_app_settings!

    setting = AppSetting.current

    expect(setting).to be_persisted
    expect(setting.singleton_key).to eq(AppSetting::SINGLETON_KEY)
    expect(AppSetting.where(singleton_key: AppSetting::SINGLETON_KEY).count).to eq(1)
    reset_app_settings!
  end

  it ".current returns the existing row on subsequent calls" do
    existing = AppSetting.current

    expect { AppSetting.current }.not_to change(AppSetting, :count)
    expect(AppSetting.current).to eq(existing)
  end

  it ".current converges on the singleton when another caller wins the create race" do
    AppSetting.current.update!(polling_paused: true)

    allow(AppSetting).to receive(:find_or_create_by!).and_wrap_original do |method, *args, **kwargs, &block|
      allow(AppSetting).to receive(:find_or_create_by!).and_call_original
      raise ActiveRecord::RecordNotUnique.new("index_app_settings_on_singleton_key")
    end

    race_loser = AppSetting.current
    subsequent_caller = AppSetting.current

    expect(AppSetting.count).to eq(1)
    expect(race_loser).to eq(AppSetting.first)
    expect(subsequent_caller).to eq(race_loser)
    expect(race_loser.polling_paused).to be true
  end

  describe ".beta_mode_enabled?" do
    def instantiated_app_settings
      loaded = []
      subscriber = ActiveSupport::Notifications.subscribe("instantiation.active_record") do |*, payload|
        loaded << payload[:class_name]
      end
      yield
      loaded.count("AppSetting")
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end

    it "reads the flag without loading the settings row" do
      AppSetting.current.update!(beta_mode_enabled: true)

      expect(instantiated_app_settings { expect(AppSetting.beta_mode_enabled?).to be(true) }).to eq(0)
    end

    it "answers false for a row that does not exist yet, and creates it as current does" do
      reset_app_settings!

      expect(AppSetting.beta_mode_enabled?).to be(false)
      expect(AppSetting.where(singleton_key: AppSetting::SINGLETON_KEY).count).to eq(1)
      reset_app_settings!
    end

    it "answers from the settings a request has cached" do
      AppSetting.current.update!(beta_mode_enabled: false)

      AppSetting.with_current_cache do
        AppSetting.current.beta_mode_enabled = true

        expect(AppSetting.beta_mode_enabled?).to be(true)
      end
    end
  end

  it "rejects non-sentinel singleton keys" do
    setting = AppSetting.new(singleton_key: 2)

    expect(setting).not_to be_valid
    expect(setting.errors[:singleton_key]).to be_present
  end

  # Regression: a process that loaded the columns before the drop migration
  # kept selecting host_admission_policy, failing every job in production.
  it "keeps recently dropped columns ignored so pre-migration processes never select them" do
    expect(AppSetting.ignored_columns).to include("host_admission_policy", "user_daily_spend_budget_usd")
  end

  it "enforces one sentinel row at the database level" do
    AppSetting.current

    expect {
      AppSetting.create!(singleton_key: AppSetting::SINGLETON_KEY)
    }.to raise_error(ActiveRecord::RecordNotUnique)
    reset_app_settings!
  end

  describe ".with_current_cache" do
    it "keeps handing out the cached instance after that instance is saved" do
      AppSetting.with_current_cache do
        current = AppSetting.current
        current.update!(polling_paused: !current.polling_paused?)

        expect(AppSetting.current).to equal(current)
      end
    end

    it "reads the row again after another instance saves it" do
      AppSetting.with_current_cache do
        paused = AppSetting.current.polling_paused?
        AppSetting.find(AppSetting.current.id).update!(polling_paused: !paused)

        expect(AppSetting.current.polling_paused?).to eq(!paused)
      end
    end
  end

  describe "SYRUS_BOOT_POLLING_PAUSED seeding" do
    it "treats a truthy env value as paused for first-create seeding" do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("SYRUS_BOOT_POLLING_PAUSED").and_return("1")

      expect(AppSetting.boot_polling_paused_default).to be true
    end

    it "leaves polling running on the first create by default" do
      reset_app_settings!

      # Pin the env-absent precondition: an operator may have explicitly set
      # SYRUS_BOOT_POLLING_PAUSED in the test process environment.
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("SYRUS_BOOT_POLLING_PAUSED").and_return(nil)

      expect(AppSetting.current.polling_paused).to be false
    end

    it "treats an explicitly falsy env value as not paused" do
      reset_app_settings!

      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("SYRUS_BOOT_POLLING_PAUSED").and_return("no")

      expect(AppSetting.current.polling_paused).to be false
    end

    # It seeds the DB row once; it must not override later console changes.
    it "does not re-pause an existing row even when the env is set" do
      AppSetting.current.update!(polling_paused: false)

      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("SYRUS_BOOT_POLLING_PAUSED").and_return("1")

      expect(AppSetting.current.polling_paused).to be false
    end
  end

  it ".signups_open? defaults to false" do
    expect(AppSetting.signups_open?).to be false
  end

  it ".signups_open? reflects the toggle" do
    AppSetting.current.update!(signups_open: true)
    expect(AppSetting.signups_open?).to be true
  end

  it "defaults the agent concurrency cap on for fresh instances" do
    setting = AppSetting.current

    expect(setting.max_concurrent_agent_runs).to eq(3)
  end

  it ".repository_full_poll_interval_hours defaults to 24 and reflects the setting" do
    expect(AppSetting.repository_full_poll_interval_hours).to eq(24)

    AppSetting.current.update!(repository_full_poll_interval_hours: 6)

    expect(AppSetting.repository_full_poll_interval_hours).to eq(6)
  end

  it ".grade_max_iterations defaults to 5 and reflects the setting" do
    expect(AppSetting.grade_max_iterations).to eq(5)

    AppSetting.current.update!(grade_max_iterations: 2)

    expect(AppSetting.grade_max_iterations).to eq(2)
  end

  it "leaves merge-train failure behavior to the policy rungs" do
    expect(described_class).not_to respond_to(
      :merge_train_keeps_assembly_on_failure?,
      :merge_train_keeps_fixes_on_failure?
    )
  end

  it ".adversarial_review_rounds defaults to 0 and reflects the setting" do
    expect(AppSetting.adversarial_review_rounds).to eq(0)

    AppSetting.current.update!(adversarial_review_rounds: 2)

    expect(AppSetting.adversarial_review_rounds).to eq(2)
  end

  it "rejects grade_max_iterations above 10" do
    expect(AppSettingRegistry.fetch(:grade_max_iterations).max).to eq(10)

    setting = AppSetting.current
    setting.grade_max_iterations = 11

    expect(setting).not_to be_valid
    expect(setting.errors.where(:grade_max_iterations, :less_than_or_equal_to, count: 10)).to be_present
  end

  it "rejects negative adversarial_review_rounds" do
    expect(AppSettingRegistry.fetch(:adversarial_review_rounds).min).to eq(0)

    setting = AppSetting.current
    setting.adversarial_review_rounds = -1

    expect(setting).not_to be_valid
    expect(setting.errors.where(:adversarial_review_rounds, :greater_than_or_equal_to, count: 0)).to be_present
  end

  it "rejects zero for failure and merge-train thresholds that are used as hard caps" do
    expect(AppSettingRegistry.fetch(:max_job_failures).min).to eq(1)
    expect(AppSettingRegistry.fetch(:merge_train_max_size).min).to eq(1)
    expect(AppSettingRegistry.fetch(:merge_train_multisect_section_width).min).to eq(2)

    setting = AppSetting.current
    setting.max_job_failures = 0
    setting.merge_train_max_size = 0
    setting.merge_train_multisect_section_width = 1

    expect(setting).not_to be_valid
    expect(setting.errors.where(:max_job_failures, :greater_than_or_equal_to, count: 1)).to be_present
    expect(setting.errors.where(:merge_train_max_size, :greater_than_or_equal_to, count: 1)).to be_present
    expect(setting.errors.where(:merge_train_multisect_section_width, :greater_than_or_equal_to, count: 2)).to be_present
  end

  it ".merge_train_multisect_section_width defaults to 4 and reflects the setting" do
    expect(AppSetting.merge_train_multisect_section_width).to eq(4)

    AppSetting.current.update!(merge_train_multisect_section_width: 3)

    expect(AppSetting.merge_train_multisect_section_width).to eq(3)
  end

  it ".video_retention_days returns the column value (default 7)" do
    expect(AppSetting.video_retention_days).to eq(7)

    AppSetting.current.update!(video_retention_days: 14)

    expect(AppSetting.video_retention_days).to eq(14)
  end

  it ".video_storage_budget_bytes converts the MB column to bytes (default 2048MB)" do
    expect(AppSetting.video_storage_budget_bytes).to eq(2048 * 1024 * 1024)

    AppSetting.current.update!(video_storage_budget_mb: 5)

    expect(AppSetting.video_storage_budget_bytes).to eq(5 * 1024 * 1024)
  end

  it ".video_storage_budget_bytes is 0 (unlimited) when the MB column is 0" do
    AppSetting.current.update!(video_storage_budget_mb: 0)

    expect(AppSetting.video_storage_budget_bytes).to eq(0)
  end

  it ".chat_coding_workspace_budget_bytes converts the MB column to bytes (default 10 GB)" do
    expect(AppSetting.chat_coding_workspace_budget_bytes).to eq(10.gigabytes)

    AppSetting.current.update!(chat_coding_workspace_budget_mb: 20_000)

    expect(AppSetting.chat_coding_workspace_budget_bytes).to eq(20_000 * 1024 * 1024)
  end

  it ".retention_available_space_override_bytes is nil (unset) when the GB column is 0" do
    expect(AppSetting.retention_available_space_override_bytes).to be_nil
  end

  it ".retention_available_space_override_bytes converts the GB column to bytes when set" do
    AppSetting.current.update!(retention_available_space_override_gb: 50)

    expect(AppSetting.retention_available_space_override_bytes).to eq(50.gigabytes)
  end

  it "rejects a negative chat_coding_workspace_budget_mb but allows 0 (unlimited)" do
    setting = AppSetting.current

    setting.chat_coding_workspace_budget_mb = -1
    expect(setting).not_to be_valid

    setting.chat_coding_workspace_budget_mb = 0
    expect(setting).to be_valid
  end

  it "defaults workflow admission policy to whole_workflow and validates known policies" do
    setting = AppSetting.current

    expect(setting.workflow_admission_policy).to eq("whole_workflow")
    expect(AppSetting.workflow_admission_policy).to eq("whole_workflow")
    expect(AppSetting.workflow_admission_phase_aware?).to be(false)

    setting.workflow_admission_policy = "phase_aware"
    expect(setting).to be_valid

    setting.workflow_admission_policy = "bogus"
    expect(setting).not_to be_valid
    expect(setting.errors[:workflow_admission_policy]).to be_present
  end

  # Guard against the destructive-cutoff footgun: retention 0/negative would
  # make the prune cutoff land at/after now and purge every stored video.
  it "rejects a video_retention_days below 1" do
    setting = AppSetting.current

    [ 0, -1 ].each do |bad|
      setting.video_retention_days = bad
      expect(setting).not_to be_valid
      expect(setting.errors[:video_retention_days]).to be_present
    end

    setting.video_retention_days = 1
    expect(setting).to be_valid
  end

  it "rejects a negative video_storage_budget_mb but allows 0 (unlimited)" do
    setting = AppSetting.current

    setting.video_storage_budget_mb = -1
    expect(setting).not_to be_valid

    setting.video_storage_budget_mb = 0
    expect(setting).to be_valid
  end

  it "reports whether a GitHub App has been registered" do
    setting = AppSetting.current
    expect(setting.github_app_registered?).to be false

    setting.update!(github_app_id: 123)
    expect(setting.github_app_registered?).to be true
    expect(AppSetting.github_app_registered?).to be true
  end

  it "stores GitHub App ids beyond 32-bit integer range" do
    setting = AppSetting.current

    setting.update!(github_app_id: 9_876_543_210)

    expect(setting.reload.github_app_id).to eq(9_876_543_210)
  end

  it "encrypts GitHub App secrets at rest" do
    setting = AppSetting.current
    setting.update!(
      github_app_private_key_pem: "private-key-pem"
    )

    row = AppSetting.connection.select_one(
      "SELECT github_app_private_key_pem FROM app_settings WHERE id = #{setting.id}"
    )
    expect(row["github_app_private_key_pem"]).not_to include("private-key-pem")
    expect(setting.reload.github_app_private_key_pem).to eq("private-key-pem")
  end

  it ".proactive_rebase_commit_threshold defaults to 20 and reflects the setting" do
    expect(AppSetting.proactive_rebase_commit_threshold).to eq(20)

    AppSetting.current.update!(proactive_rebase_commit_threshold: 50)

    expect(AppSetting.proactive_rebase_commit_threshold).to eq(50)
  end

  it "rejects a proactive_rebase_commit_threshold below 1" do
    setting = AppSetting.current

    setting.proactive_rebase_commit_threshold = 0
    expect(setting).not_to be_valid
    expect(setting.errors[:proactive_rebase_commit_threshold]).to be_present

    setting.proactive_rebase_commit_threshold = 1
    expect(setting).to be_valid
  end

  it "rejects clearing non-secret settings" do
    setting = AppSetting.current

    expect {
      setting.clear_secret!("signups_open")
    }.to raise_error(ArgumentError)
  end

  describe "telegram settings" do
    it ".telegram_bot_token returns nil when not set" do
      expect(AppSetting.telegram_bot_token).to be_nil
    end

    it ".telegram_bot_token returns the stored value" do
      AppSetting.current.update!(telegram_bot_token: "secret-token-123")
      expect(AppSetting.telegram_bot_token).to eq("secret-token-123")
    end

    it "encrypts telegram_bot_token at rest" do
      AppSetting.current.update!(telegram_bot_token: "my-secret-token")

      row = AppSetting.connection.select_one(
        "SELECT telegram_bot_token FROM app_settings WHERE id = #{AppSetting.current.id}"
      )
      expect(row["telegram_bot_token"]).not_to include("my-secret-token")
      expect(AppSetting.current.reload.telegram_bot_token).to eq("my-secret-token")
    end

    it ".telegram_update_offset defaults to 0" do
      expect(AppSetting.telegram_update_offset).to eq(0)
    end

    it ".telegram_update_offset reflects the stored value" do
      AppSetting.current.update!(telegram_update_offset: 99)
      expect(AppSetting.telegram_update_offset).to eq(99)
    end

    it "no longer treats the bot tokens as clearable secrets (they are connected accounts)" do
      expect(AppSetting.clearable_secrets).not_to include("telegram_bot_token", "discord_bot_token")
      expect { AppSetting.current.clear_secret!("telegram_bot_token") }
        .to raise_error(ArgumentError)
    end
  end
end
