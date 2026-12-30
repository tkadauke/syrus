class AppSettingRegistry
  Definition = Data.define(
    :key,
    :type,
    :default,
    :category,
    :operational_meaning,
    :min,
    :max,
    :zero_means,
    :admin_editable,
    :secret,
    :surface
  ) do
    class << self
      alias_method :new_without_surface_default, :new

      def new(key:, type:, default:, category:, operational_meaning:, min:, max:, zero_means:, admin_editable:, secret:, surface: nil)
        surface ||= :admin_settings if admin_editable
        new_without_surface_default(
          key: key,
          type: type,
          default: default,
          category: category,
          operational_meaning: operational_meaning,
          min: min,
          max: max,
          zero_means: zero_means,
          admin_editable: admin_editable,
          secret: secret,
          surface: surface
        )
      end
    end

    def integer?
      type == :integer
    end

    def boolean?
      type == :boolean
    end

    def numericality_options
      return unless integer?

      { only_integer: true, allow_nil: true }.tap do |options|
        options[:greater_than_or_equal_to] = min unless min.nil?
        options[:less_than_or_equal_to] = max unless max.nil?
      end
    end

    def as_json(*)
      {
        key: key.to_s,
        type: type.to_s,
        default: default,
        category: category,
        operational_meaning: operational_meaning,
        min: min,
        max: max,
        zero_means: zero_means,
        options: AppSettingRegistry.options_for(key),
        admin_editable: admin_editable,
        secret: secret,
        surface: surface&.to_s
      }.compact
    end
  end

  BASE_DEFINITIONS = [
    Definition.new(
      key: :grade_max_iterations,
      type: :integer,
      default: 5,
      min: 1,
      max: 10,
      category: "Workflow behavior",
      operational_meaning: "Maximum number of repair-check cycles in the grader loop before a workflow fails.",
      zero_means: nil,
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :adversarial_review_rounds,
      type: :integer,
      default: 0,
      min: 0,
      max: 10,
      category: "Workflow behavior",
      operational_meaning: "Number of implement-to-adversarial-review iterations run before graders.",
      zero_means: "Adversarial review is disabled instance-wide.",
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :security_review_rounds,
      type: :integer,
      default: 0,
      min: 0,
      max: 10,
      category: "Workflow behavior",
      operational_meaning: "Number of implement-to-security-review iterations run before graders.",
      zero_means: "Security review is disabled instance-wide.",
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :max_job_failures,
      type: :integer,
      default: 3,
      min: 1,
      max: nil,
      category: "Workflow behavior",
      operational_meaning: "Consecutive failure threshold used by scheduled task auto-pause and provider retry suppression.",
      zero_means: nil,
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :rebase_failure_cooldown_minutes,
      type: :integer,
      default: 60,
      min: 0,
      max: nil,
      category: "Workflow behavior",
      operational_meaning: "Cooldown period in minutes between consecutive rebase-Workflow failures for the same PR before a retry is allowed.",
      zero_means: "No cooldown; rebase retries are never rate-limited.",
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :wakeup_chain_limit,
      type: :integer,
      default: 100,
      min: 1,
      max: 10_000,
      category: "Chat",
      operational_meaning: "Longest chain of self-scheduled chat wakeups, each scheduled by the previous wakeup's turn, before the agent must ask the user to continue. A human message starts a new chain.",
      zero_means: nil,
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :contained_chat_execution,
      type: :string,
      default: "off",
      min: nil,
      max: nil,
      category: "Agents",
      operational_meaning: "Whether chat agent turns run inside the container_execution backend: 'off' runs them on the worker, 'preferred' contains them when a backend is available and runs them on the worker when it is not, 'required' fails the turn when no backend is available. Applies to every chat agent alike -- a coworker is not treated differently from any other chat.",
      zero_means: nil,
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :merge_train_failure_policy,
      type: :string,
      default: "restart",
      min: nil,
      max: nil,
      category: "Landing queue",
      operational_meaning: "What happens to an assembled merge train when it fails: 'restart' discards the assembly and hands every member back individually; 'keep_assembly' preserves the train and its integration branch when the failure was infrastructure, so the retry reuses it; 'keep_fixes' rebuilds stale trains while replaying previous repair commits when safe.",
      zero_means: nil,
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :merge_train_max_size,
      type: :integer,
      default: 20,
      min: 1,
      max: nil,
      category: "Landing queue",
      operational_meaning: "Maximum number of unrelated PRs in one job-bundle train. Epic trains are not capped — their children are a linear stack.",
      zero_means: nil,
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :merge_train_multisect_section_width,
      type: :integer,
      default: 4,
      min: 2,
      max: 16,
      category: "Landing queue",
      operational_meaning: "Number of sections used per round by the focused merge-train multisect attribution rung.",
      zero_means: nil,
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :signups_open,
      type: :boolean,
      default: false,
      min: nil,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Allows new user registrations on the instance.",
      zero_means: nil,
      admin_editable: true,
      secret: false
    ),
    Definition.new(
      key: :ui_engagement_telemetry_enabled,
      type: :boolean,
      default: false,
      min: nil,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Collects per-user active and visible time for the allowlisted Job, review, and chat pages; samples are retained for 90 days.",
      zero_means: nil,
      admin_editable: true,
      secret: false
    ),
    Definition.new(
      key: :beta_mode_enabled,
      type: :boolean,
      default: false,
      min: nil,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Opts this self-hosted instance into beta mode so admins may explicitly enable beta or experimental capabilities.",
      zero_means: nil,
      admin_editable: true,
      secret: false
    ),
    Definition.new(
      key: :polling_paused,
      type: :boolean,
      default: false,
      min: nil,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Emergency kill switch that pauses repository, pull request, merge-state, and scheduled-task polling.",
      zero_means: nil,
      admin_editable: false,
      secret: false,
      surface: :admin_console
    ),
    Definition.new(
      key: :telegram_bot_handle,
      type: :string,
      default: nil,
      min: nil,
      max: nil,
      category: "External platforms",
      operational_meaning: "Legacy Telegram bot handle. The handle is now resolved from the bot itself through its connected account; this value is only shown while an unmigrated legacy token is still in use.",
      zero_means: nil,
      admin_editable: false,
      secret: false
    ),
    Definition.new(
      key: :plugin_manifest_signing_key,
      type: :text,
      default: nil,
      min: nil,
      max: nil,
      category: "Plugins",
      operational_meaning: "Encrypted private seed used to sign the external-plugin desired-state manifest.",
      zero_means: nil,
      admin_editable: false,
      secret: true
    ),
    Definition.new(
      key: :telegram_bot_token,
      type: :string,
      default: nil,
      min: nil,
      max: nil,
      category: "External platforms",
      operational_meaning: "Legacy encrypted Telegram bot token. The token now lives in an instance-owned connected account; this column is only read to migrate an existing token and is cleared once the account is verified.",
      zero_means: nil,
      admin_editable: false,
      secret: true
    ),
    Definition.new(
      key: :telegram_update_offset,
      type: :integer,
      default: 0,
      min: 0,
      max: nil,
      category: "External platforms",
      operational_meaning: "Last Telegram update offset consumed by the long-polling Telegram adapter.",
      zero_means: "Polling starts from Telegram's current backlog cursor.",
      admin_editable: false,
      secret: false
    ),
    Definition.new(
      key: :discord_bot_token,
      type: :string,
      default: nil,
      min: nil,
      max: nil,
      category: "External platforms",
      operational_meaning: "Legacy encrypted Discord bot token. The token now lives in an instance-owned connected account; this column is only read to migrate an existing token and is cleared once the account is verified.",
      zero_means: nil,
      admin_editable: false,
      secret: true
    ),
    Definition.new(
      key: :runs_paused,
      type: :boolean,
      default: false,
      min: nil,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Emergency kill switch that keeps workflow Runs queued without losing state.",
      zero_means: nil,
      admin_editable: false,
      secret: false,
      surface: :admin_console
    ),
    Definition.new(
      key: :permissions_enforced,
      type: :boolean,
      default: true,
      min: nil,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Master switch for the whole permission system. Turned off, every capability is allowed: nothing is asked and nothing is denied by policy, for every surface and role at once. It exists because a permission system that misclassifies a single tool can make the product unusable while that misclassification is diagnosed, and an operator needs one lever for that rather than a profile change per surface. Authentication, repository access, and each tool's own argument validation are unaffected.",
      zero_means: nil,
      admin_editable: false,
      secret: false,
      surface: :admin_console
    ),
    Definition.new(
      key: :report_issue_repo_slug,
      type: :string,
      default: "tkadauke/syrus",
      min: nil,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Repository slug used for in-app bug report routing and the Report an issue UI link.",
      zero_means: nil,
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :max_concurrent_agent_runs,
      type: :integer,
      default: 3,
      min: 0,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Default cap on concurrently executing agent Runs per provider subscription, for subscriptions without their own limit. The cap paces how fast each subscription spends tokens.",
      zero_means: "Subscriptions without their own limit are uncapped; each worker is bounded only by its per-pod JOB_CONCURRENCY.",
      admin_editable: true,
      secret: false
    ),
    Definition.new(
      key: :prepared_layer_cache_gb,
      type: :integer,
      default: 10,
      min: 0,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Per-worker disk budget, in GB, for the cache of prepared workspace trees that grader checkouts are materialized from. Least-recently-used trees are evicted once a worker is over budget, or whenever its data root is under disk pressure. SYRUS_PREPARED_LAYER_CACHE_GB overrides this on an individual worker, for hosts whose disk differs from the fleet.",
      zero_means: "No size budget; trees are only evicted when the data root is under disk pressure.",
      admin_editable: true,
      secret: false
    ),
    Definition.new(
      key: :max_in_flight_workflows,
      type: :integer,
      default: 0,
      min: 0,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Cap on how many Job workflows may be admitted and unfinished at once, so some finish before more start. Checked only when a workflow is first admitted; work already in flight is never held up by it, and infrastructure workflows (landing, main-branch health, repairs) are exempt.",
      zero_means: "No limit on in-flight workflows; admission is bounded only by measured host capacity.",
      admin_editable: true,
      secret: false
    ),
    Definition.new(
      key: :repository_full_poll_interval_hours,
      type: :integer,
      default: 24,
      min: 1,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Maximum age, in hours, of a repository's last successful full issue poll before the next autonomous issue poll reconciles without a GitHub updated_at cursor.",
      zero_means: nil,
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :proactive_rebase_commit_threshold,
      type: :integer,
      default: 20,
      min: 1,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Commits-behind threshold that triggers proactive PR rebase maintenance while mergeability is still clean.",
      zero_means: nil,
      admin_editable: true,
      secret: false
    ),
    Definition.new(
      key: :show_work_unit_debug,
      type: :boolean,
      default: false,
      min: nil,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Shows WorkIntent and WorkUnit debugging panels on user-facing Job workflow tabs. Admin Work Units remains visible regardless of this setting.",
      zero_means: nil,
      admin_editable: true,
      secret: false
    ),
    Definition.new(
      key: :workflow_admission_control_enabled,
      type: :boolean,
      default: false,
      min: nil,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Opt-in soft capacity pacing for shared, multi-user instances, covering workflow admission, host-local reservations and staggering, global agent concurrency, and per-actor fair share. Hard worker safety remains active when disabled.",
      zero_means: nil,
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :workflow_admission_policy,
      type: :string,
      default: "whole_workflow",
      min: nil,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Admission control policy: 'whole_workflow' reserves capacity for an entire Workflow at once; 'phase_aware' admits one phase at a time.",
      zero_means: nil,
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :macos_worker_desired_release,
      type: :json,
      default: nil,
      min: nil,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Desired native macOS worker release metadata consumed by pull-based external Mac worker updaters.",
      zero_means: nil,
      admin_editable: false,
      secret: false
    ),
    Definition.new(
      key: :coworker_environment_policy,
      type: :json,
      default: nil,
      min: nil,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Operator overrides for coworker environment builds, verification, base images, revocation, cache, and scratch space, merged over the built-in defaults. Edited through the dedicated environment policy admin endpoint.",
      zero_means: nil,
      admin_editable: false,
      secret: false
    ),
    Definition.new(
      key: :workflow_admission_control_changed_at,
      type: :datetime,
      default: nil,
      min: nil,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Timestamp of the last change to workflow admission control settings; for audit purposes.",
      zero_means: nil,
      admin_editable: false,
      secret: false
    ),
    Definition.new(
      key: :workflow_admission_control_changed_by_user_id,
      type: :integer,
      default: nil,
      min: nil,
      max: nil,
      category: "Instance operations",
      operational_meaning: "ID of the user who last changed workflow admission control settings; for audit purposes.",
      zero_means: nil,
      admin_editable: false,
      secret: false
    ),
    Definition.new(
      key: :github_app_id,
      type: :bigint,
      default: nil,
      min: nil,
      max: nil,
      category: "GitHub App",
      operational_meaning: "Numeric ID of the registered GitHub App.",
      zero_means: nil,
      admin_editable: false,
      secret: false
    ),
    Definition.new(
      key: :github_app_private_key_pem,
      type: :text,
      default: nil,
      min: nil,
      max: nil,
      category: "GitHub App",
      operational_meaning: "Encrypted RSA private key PEM used to sign GitHub App JWTs.",
      zero_means: nil,
      admin_editable: false,
      secret: true
    ),
    Definition.new(
      key: :github_app_slug,
      type: :string,
      default: nil,
      min: nil,
      max: nil,
      category: "GitHub App",
      operational_meaning: "URL slug of the registered GitHub App.",
      zero_means: nil,
      admin_editable: false,
      secret: false
    ),
    Definition.new(
      key: :github_app_registered_at,
      type: :datetime,
      default: nil,
      min: nil,
      max: nil,
      category: "GitHub App",
      operational_meaning: "Timestamp for GitHub App registration; informational only.",
      zero_means: nil,
      admin_editable: false,
      secret: false
    ),
    Definition.new(
      key: :github_app_installation_sync_started_at,
      type: :datetime,
      default: nil,
      min: nil,
      max: nil,
      category: "GitHub App",
      operational_meaning: "Timestamp when the most recent GitHub App installation sync began.",
      zero_means: nil,
      admin_editable: false,
      secret: false
    ),
    Definition.new(
      key: :github_app_installation_sync_succeeded_at,
      type: :datetime,
      default: nil,
      min: nil,
      max: nil,
      category: "GitHub App",
      operational_meaning: "Timestamp when the most recent GitHub App installation sync completed successfully.",
      zero_means: nil,
      admin_editable: false,
      secret: false
    ),
    Definition.new(
      key: :github_app_installation_sync_duration_ms,
      type: :integer,
      default: nil,
      min: nil,
      max: nil,
      category: "GitHub App",
      operational_meaning: "Duration in milliseconds of the most recent GitHub App installation sync.",
      zero_means: nil,
      admin_editable: false,
      secret: false
    ),
    Definition.new(
      key: :github_app_installation_sync_records_seen,
      type: :integer,
      default: nil,
      min: nil,
      max: nil,
      category: "GitHub App",
      operational_meaning: "Number of installation records processed during the most recent GitHub App installation sync.",
      zero_means: nil,
      admin_editable: false,
      secret: false
    ),
    Definition.new(
      key: :github_app_installation_sync_error_class,
      type: :string,
      default: nil,
      min: nil,
      max: nil,
      category: "GitHub App",
      operational_meaning: "Exception class name from the most recent failed GitHub App installation sync; nil when the last sync succeeded.",
      zero_means: nil,
      admin_editable: false,
      secret: false
    ),
    Definition.new(
      key: :github_app_installation_sync_error_message,
      type: :text,
      default: nil,
      min: nil,
      max: nil,
      category: "GitHub App",
      operational_meaning: "Error message from the most recent failed GitHub App installation sync; nil when the last sync succeeded.",
      zero_means: nil,
      admin_editable: false,
      secret: false
    ),
    Definition.new(
      key: :video_retention_days,
      type: :integer,
      default: 7,
      min: 1,
      max: nil,
      category: "Video walkthroughs",
      operational_meaning: "Days to retain stored walkthrough video blobs before pruning; analysis and screenshots persist.",
      zero_means: nil,
      admin_editable: true,
      secret: false
    ),
    Definition.new(
      key: :video_storage_budget_mb,
      type: :integer,
      default: 2048,
      min: 0,
      max: nil,
      category: "Video walkthroughs",
      operational_meaning: "Instance-wide storage budget for walkthrough video blobs, in megabytes.",
      zero_means: "Size cap is disabled; time-based retention still applies.",
      admin_editable: true,
      secret: false
    ),
    Definition.new(
      key: :chat_coding_workspace_budget_mb,
      type: :integer,
      default: 10_240,
      min: 0,
      max: nil,
      category: "Coding-Mode workspaces",
      operational_meaning: "Instance-wide disk budget for retained Coding-Mode chat checkouts, in megabytes.",
      zero_means: "Size cap is disabled; idle reclaim and reclaim-on-handoff still apply.",
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :retention_available_space_override_gb,
      type: :integer,
      default: 0,
      min: 0,
      max: nil,
      category: "Data retention",
      operational_meaning: "Manual fallback for available disk space shown on the retention sizing admin page, in gigabytes, used when automatic inference (SQLite data-root disk usage, or a locally-readable MySQL datadir) can't determine it.",
      zero_means: "Unset; Syrus falls back to automatic available-space inference and reports it as unknown when that also fails.",
      admin_editable: true,
      secret: false
    ),
    Definition.new(
      key: :workflow_step_resource_profile_input_retention_days,
      type: :integer,
      default: 180,
      min: 0,
      max: nil,
      category: "Data retention",
      operational_meaning: "Lookback window used when rebuilding workflow step resource profiles; this does not delete rows.",
      zero_means: "Use the full available Run resource summary history.",
      admin_editable: true,
      secret: false
    ),
    Definition.new(
      key: :coworker_environment_rollback_retention_count,
      type: :integer,
      default: 2,
      min: 0,
      max: nil,
      category: "Data retention",
      operational_meaning: "Number of prior verified Coworker environment images retained as rollback targets.",
      zero_means: "Retain only the active Coworker environment image.",
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :coworker_environment_launch_failure_threshold,
      type: :integer,
      default: 3,
      min: 1,
      max: nil,
      category: "Data retention",
      operational_meaning: "Consecutive Coworker environment launch failures required before automatic rollback.",
      zero_means: nil,
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    ),
    Definition.new(
      key: :main_concern_report_threshold,
      type: :integer,
      default: 2,
      min: 1,
      max: nil,
      category: "Instance operations",
      operational_meaning: "Minimum repeated broken-main reports before the aggregator surfaces a main-branch concern.",
      zero_means: nil,
      admin_editable: true,
      secret: false,
      surface: :admin_settings
    )
  ].freeze

  def self.definitions
    BASE_DEFINITIONS
  end

  def self.fetch(key)
    definitions.index_by(&:key).fetch(key.to_sym)
  end

  def self.admin_editable_keys
    definitions.select(&:admin_editable).map(&:key)
  end

  def self.keys_for_surface(surface)
    definitions.select { |definition| definition.surface == surface.to_sym }.map(&:key)
  end

  def self.admin_settings_keys
    keys_for_surface(:admin_settings)
  end

  def self.admin_console_keys
    keys_for_surface(:admin_console)
  end

  def self.non_secret_admin_settings_keys
    definitions.select { |definition| definition.surface == :admin_settings && !definition.secret }.map(&:key)
  end

  def self.options_for(key)
    {
      workflow_admission_policy: AppSetting::WORKFLOW_ADMISSION_POLICIES,
      merge_train_failure_policy: AppSetting::MERGE_TRAIN_FAILURE_POLICIES
    }[key.to_sym]
  end

  def self.metadata_for(keys = definitions.map(&:key))
    keys.map { |key| fetch(key).as_json }
  end
end
