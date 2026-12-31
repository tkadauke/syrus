class AppSetting < ApplicationRecord
  validate :valid_coworker_environment_policy
  validates :coworker_environment_rollback_retention_count,
            numericality: { only_integer: true, greater_than_or_equal_to: 0 }, allow_nil: true
  validates :coworker_environment_launch_failure_threshold,
            numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  SINGLETON_KEY = 1
  DEFAULT_REPORT_ISSUE_REPO_SLUG = "tkadauke/syrus".freeze

  # A dropped column stays ignored for at least one release: a process that
  # loaded AppSetting's columns before the drop migration ran keeps selecting
  # it otherwise, and every query on the settings row -- which nearly every
  # job makes -- fails until that process restarts. Dropping
  # host_admission_policy without this took production's job execution down.
  self.ignored_columns += %w[user_daily_spend_budget_usd host_admission_policy]

  # Bot tokens used to be clearable here; they are now instance-owned connected
  # accounts, managed on the connected accounts page. No secret remains.
  CLEARABLE_SECRETS = {}.freeze

  WORKFLOW_ADMISSION_POLICIES = %w[whole_workflow phase_aware].freeze
  # How a worker decides whether it can take more work.
  #
  #   prediction -- forecast each step's cost from measured profiles, sum the
  #                 forecasts, compare to a budget. Accurate only where a
  #                 profile exists; everything else falls back to a flat share
  #                 of the host, which over-estimates heavily.
  #   usage      -- read what the host is actually doing. Memory PSI reports
  #                 whether processes are stalling on memory, which is the
  #                 condition that matters; a cgroup sitting near its limit
  #                 while reclaiming happily is not in trouble.

  # What happens to an assembled merge train when its workflow fails.
  #
  #   restart       the historical behaviour: terminalize the train, delete
  #                 the integration branch, and hand every member back to
  #                 LandingFailureHandler. The next attempt re-derives its
  #                 membership from the approved pool and regrades from
  #                 scratch -- so a train of a dozen Jobs stopped by one
  #                 infrastructure failure discards the whole assembly.
  #   keep_assembly leave the train and its integration branch intact when
  #                 the failure was infrastructure rather than a member's
  #                 code, so the retry reuses the assembly. This is the same
  #                 preservation the continuation-retry path already does,
  #                 widened to any retryable failure.
  #   keep_fixes    terminalize the stale train on retryable rebuild-required
  #                 failures, but keep its integration branch long enough for
  #                 the replacement train to replay non-member repair commits
  #                 after rebuilding member work on the current base.
  MERGE_TRAIN_FAILURE_POLICIES = %w[restart keep_assembly keep_fixes].freeze

  AppSettingRegistry.definitions.each do |definition|
    next unless definition.numericality_options

    validates definition.key, numericality: definition.numericality_options
  end
  validates :rebase_failure_cooldown_minutes, numericality: {
    only_integer: true,
    greater_than_or_equal_to: 0
  }
  validates :workflow_admission_control_enabled, inclusion: { in: [ true, false ] }
  validates :workflow_admission_policy, inclusion: { in: WORKFLOW_ADMISSION_POLICIES }
  # Whether chat agent turns run inside the container_execution backend.
  #
  #   off       no containment is requested; turns run on the worker, which is
  #             the only correct default because containment depends on a
  #             disabled-by-default plugin plus a configured Docker launch
  #             environment on every worker that might take the turn.
  #   preferred contain the turn when a backend is actually available, run on
  #             the worker when it is not. The migration path: operators can
  #             turn it on and watch it take effect without risking an outage
  #             if one worker is misconfigured.
  #   required  fail the turn when no backend is available. The only mode that
  #             makes containment a security boundary rather than a preference,
  #             and therefore the only one worth enabling once `preferred` has
  #             proven the fleet can actually launch containers.
  CONTAINED_CHAT_EXECUTION_MODES = %w[ off preferred required ].freeze

  validates :merge_train_failure_policy, inclusion: { in: MERGE_TRAIN_FAILURE_POLICIES }
  validates :contained_chat_execution, inclusion: { in: CONTAINED_CHAT_EXECUTION_MODES }, if: -> { has_attribute?(:contained_chat_execution) }
  validates :report_issue_repo_slug, presence: true
  validates :singleton_key, inclusion: { in: [ SINGLETON_KEY ] }

  belongs_to :workflow_admission_control_changed_by_user, class_name: "User", optional: true

  after_commit :refresh_beta_mode_capability_caches, if: :beta_mode_enabled_changed?
  after_save :clear_registry_beta_mode_cache, if: :beta_mode_enabled_changed?
  after_save :forget_current_cache

  encrypts :github_app_private_key_pem
  encrypts :telegram_bot_token
  encrypts :discord_bot_token
  encrypts :plugin_manifest_signing_key

  # Singleton row. .current returns the only record, creating it if missing.
  # On the very first create (fresh database), an explicitly configured
  # SYRUS_BOOT_POLLING_PAUSED value can seed polling paused. Installations do
  # not set it by default; `install.sh --pause-polling` is the operator escape
  # hatch. It seeds the DB row once, so later console changes remain durable.
  def self.current
    if Thread.current[:syrus_app_setting_current_cache_enabled] && Thread.current[:syrus_app_setting_current]
      return Thread.current[:syrus_app_setting_current]
    end

    current = find_or_create_by!(singleton_key: SINGLETON_KEY) do |setting|
      setting.polling_paused = boot_polling_paused_default
    end
    Thread.current[:syrus_app_setting_current] = current if Thread.current[:syrus_app_setting_current_cache_enabled]
    current
  rescue ActiveRecord::RecordNotUnique
    current = find_by!(singleton_key: SINGLETON_KEY)
    Thread.current[:syrus_app_setting_current] = current if Thread.current[:syrus_app_setting_current_cache_enabled]
    current
  end

  def self.with_current_cache
    previous_enabled = Thread.current[:syrus_app_setting_current_cache_enabled]
    previous_current = Thread.current[:syrus_app_setting_current]
    Thread.current[:syrus_app_setting_current_cache_enabled] = true
    Thread.current[:syrus_app_setting_current] = nil
    yield
  ensure
    Thread.current[:syrus_app_setting_current_cache_enabled] = previous_enabled
    Thread.current[:syrus_app_setting_current] = previous_current
  end

  # Only true when SYRUS_BOOT_POLLING_PAUSED is an explicitly truthy value;
  # otherwise the column's own `default: false` applies. Whitelisted (not
  # ActiveModel::Type::Boolean, which casts every unrecognized non-empty
  # string — including "no"/"off"/"disabled" — to true) so a fresh production
  # boot cannot be seeded paused by an "obviously falsy" env value.
  BOOT_TRUTHY_VALUES = %w[1 true yes on].freeze

  def self.boot_polling_paused_default
    BOOT_TRUTHY_VALUES.include?(ENV["SYRUS_BOOT_POLLING_PAUSED"].to_s.strip.downcase)
  end

  def self.signups_open?
    current.signups_open
  end

  # 0 = unlimited.
  def self.max_concurrent_agent_runs
    current.max_concurrent_agent_runs
  end

  def self.max_in_flight_workflows
    current.max_in_flight_workflows
  end

  def self.prepared_layer_cache_gb
    current.prepared_layer_cache_gb
  end

  def self.repository_full_poll_interval_hours
    current.repository_full_poll_interval_hours
  end

  def self.proactive_rebase_commit_threshold
    current.proactive_rebase_commit_threshold
  end

  def self.show_work_unit_debug?
    current.show_work_unit_debug
  end

  def self.beta_mode_enabled?
    stored = stored_beta_mode_enabled
    stored.nil? ? current.beta_mode_enabled : stored
  end

  # The flag alone, or nil before the settings row exists. Feature reads it
  # to build every flag cache, and the plugin registry per lookup; loading
  # the singleton row for it -- some fifty columns, encrypted ones among
  # them -- was the most expensive part of both. A request that caches its
  # settings row reads that row instead, once, since it will need it anyway.
  def self.stored_beta_mode_enabled
    return current.beta_mode_enabled if Thread.current[:syrus_app_setting_current_cache_enabled]

    where(singleton_key: SINGLETON_KEY).pick(:beta_mode_enabled)
  end

  def self.ui_engagement_telemetry_enabled?
    current.ui_engagement_telemetry_enabled
  end

  def self.macos_worker_desired_release
    current.macos_worker_desired_release.presence || {}
  end

  def self.rebase_failure_cooldown_minutes
    current.rebase_failure_cooldown_minutes
  end

  def self.workflow_admission_control_enabled?
    current.workflow_admission_control_enabled
  end

  def self.workflow_admission_policy
    current.workflow_admission_policy.presence_in(WORKFLOW_ADMISSION_POLICIES) || "whole_workflow"
  end

  def self.workflow_admission_phase_aware?
    workflow_admission_policy == "phase_aware"
  end

  def self.max_job_failures
    current.max_job_failures
  end

  def self.grade_max_iterations
    current.grade_max_iterations
  end

  def self.adversarial_review_rounds
    current.adversarial_review_rounds
  end

  def self.security_review_rounds
    current.security_review_rounds
  end

  def self.main_concern_report_threshold
    current.main_concern_report_threshold
  end
  # Reads defensively because a rolling deploy guarantees a window where this
  # code runs against a schema snapshot taken before its own migration.
  # ActiveRecord defines attribute methods from the column list cached when the
  # process booted, so a pod that started before the migration has no such
  # method however long ago the column was actually added -- and this is read
  # on the chat turn path, where a NoMethodError is a broken chat rather than a
  # degraded one. Absent column means "not configured", which is the default
  # anyway. See `docs/engineering/conventions/rollout_compatibility.md`.
  def self.contained_chat_execution
    setting = current
    return "off" unless setting.has_attribute?(:contained_chat_execution)

    setting.contained_chat_execution.presence_in(CONTAINED_CHAT_EXECUTION_MODES) || "off"
  end

  def self.contained_chat_execution_requested? = contained_chat_execution != "off"
  def self.contained_chat_execution_required? = contained_chat_execution == "required"

  def self.merge_train_failure_policy
    current.merge_train_failure_policy.presence_in(MERGE_TRAIN_FAILURE_POLICIES) || "restart"
  end

  def self.merge_train_max_size
    current.merge_train_max_size
  end

  def self.merge_train_multisect_section_width
    current.merge_train_multisect_section_width
  end

  # Walkthrough-video media management. The analysis + screenshots persist
  # forever (they're the value); only the heavy video is time- and
  # size-bounded by VideoWalkthroughs::PruneJob.
  def self.video_retention_days
    current.video_retention_days
  end

  # Instance-wide ceiling on total stored walkthrough-video bytes. 0 disables
  # the size cap (time-based retention still applies).
  def self.video_storage_budget_bytes
    mb = current.video_storage_budget_mb
    mb.to_i.positive? ? mb * 1024 * 1024 : 0
  end

  # Instance-wide ceiling on total retained Coding-Mode chat checkout bytes
  # (the writable full clone + installed deps, ~1-2 GB each). 0 disables the
  # size cap; the idle-reclaim window (ChatWorkspace::RECLAIM_IDLE_CODING_AFTER)
  # still applies. Enforced by ChatWorkspace.reclaim_coding_over_budget! via
  # LRU eviction of the least-recently-active checkouts.
  def self.chat_coding_workspace_budget_bytes
    mb = current.chat_coding_workspace_budget_mb
    mb.to_i.positive? ? mb * 1024 * 1024 : 0
  end

  # Manual fallback for RetentionSizeSnapshotJob's available-space inference.
  # nil means unset, so the job falls back to automatic detection (and
  # reports source: "unknown" if that also comes up empty).
  def self.retention_available_space_override_bytes
    gb = current.retention_available_space_override_gb
    gb.to_i.positive? ? gb.to_i.gigabytes : nil
  end

  def self.telegram_bot_token
    current.telegram_bot_token.presence
  end

  def self.telegram_update_offset
    current.telegram_update_offset || 0
  end

  def self.telegram_bot_handle
    current.telegram_bot_handle.presence
  end

  def self.discord_bot_token
    current.discord_bot_token.presence
  end

  def self.report_issue_repo_slug
    current.report_issue_repo_slug.presence || DEFAULT_REPORT_ISSUE_REPO_SLUG
  end

  # Operator-console kill switches. Polling jobs and RunJob check
  # these and short-circuit / re-enqueue when set. Used to halt
  # the system safely during incident response without hard-killing
  # workers.
  def self.polling_paused?
    current.polling_paused
  end

  def self.runs_paused?
    current.runs_paused
  end

  # Master switch for the permission system; see Permissions::Enforcement.
  # Off means every capability is allowed, for every surface at once.
  #
  # Read defensively, because this is read on the agent-launch path: a process
  # that booted before the column landed has no method for it for the rest of
  # its life, and an unguarded read there does not degrade a run, it fails the
  # run before the agent starts. Absent column means enforced -- the behaviour
  # before the switch existed, and the same answer an unreadable settings row
  # gets. See `rollout_compatibility.md`.
  def self.permissions_enforced?
    setting = current
    return true unless setting.has_attribute?(:permissions_enforced)

    setting.permissions_enforced
  end

  def self.auto_merge_paused?
    ActiveModel::Type::Boolean.new.cast(ENV["SYRUS_AUTO_MERGE_DISABLED"])
  end

  def self.github_app_registered?
    current.github_app_registered?
  end

  def self.clearable_secrets
    CLEARABLE_SECRETS.select { |key, _label| column_names.include?(key) }
  end

  def github_app_registered?
    github_app_id.present?
  end

  def clear_secret!(secret)
    secret = secret.to_s
    raise ArgumentError, "Unknown secret: #{secret}" unless self.class.clearable_secrets.key?(secret)

    update!(secret => nil)
  end

  private

  def valid_coworker_environment_policy
    CoworkerEnvironmentPolicy.validate!(coworker_environment_policy || {})
  rescue ArgumentError => error
    errors.add(:coworker_environment_policy, error.message)
  end

  def beta_mode_enabled_changed?
    has_attribute?(:beta_mode_enabled) && saved_change_to_beta_mode_enabled?
  end

  def refresh_beta_mode_capability_caches
    Feature.clear_enabled_cache! if defined?(Feature)
    return unless defined?(Syrus::PluginRegistry)

    Syrus::PluginRegistry.clear_plugin_record_cache!
    Syrus::Installer.sync! if defined?(Syrus::Installer)
    AgenticStepKind.refresh! if Rails.application.initialized?
  end

  # The registry memoizes beta mode per request (see
  # Syrus::PluginRegistry#beta_mode_enabled?), so a change has to drop that
  # memo. This runs on save rather than on commit, unlike the capability
  # refresh above: transactional tests never commit, and an after_commit hook
  # would leave a toggled flag invisible to the registry for the rest of the
  # example that toggled it.
  def clear_registry_beta_mode_cache
    return unless defined?(Syrus::PluginRegistry)

    Syrus::PluginRegistry.clear_beta_mode_cache!
  end

  # Inside with_current_cache, `current` hands out one instance. A save
  # through any other instance drops it, so the next read sees the change.
  def forget_current_cache
    return if Thread.current[:syrus_app_setting_current].equal?(self)

    Thread.current[:syrus_app_setting_current] = nil
  end
end
