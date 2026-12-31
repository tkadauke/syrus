class Feature < ApplicationRecord
  ENABLED_CACHE_LOADED_KEY = "__all_features_loaded__".freeze
  PROCESS_CACHE_MUTEX = Mutex.new
  # A commit to a Feature clears this process's cache at once (after_commit
  # below); other processes see it within the TTL. Tests keep the production
  # TTL and clear the cache before each example (spec/support/process_caches.rb).
  DEFAULT_PROCESS_CACHE_TTL = 5.seconds

  class_attribute :process_cache_ttl, default: DEFAULT_PROCESS_CACHE_TTL

  after_commit :clear_request_enabled_cache

  normalizes :slug, with: ->(slug) { slug.to_s.strip }
  normalizes :category, with: ->(category) { category.to_s.strip }
  normalizes :name, with: ->(name) { name.to_s.strip }

  validates :slug, presence: true, uniqueness: true
  validates :category, presence: true
  validates :name, presence: true
  validate :beta_mode_enabled_when_enabling_experimental
  validate :feature_behavior_allows_enablement

  attr_accessor :name_i18n_key, :description_i18n_key

  def self.enabled?(slug)
    key = slug.to_s
    cache = Current.feature_enabled_cache ||= {}
    load_enabled_cache!(cache) unless cache[ENABLED_CACHE_LOADED_KEY]
    return cache[key] if cache.key?(key)

    cache[key] = false
  end

  def self.load_enabled_cache!(cache)
    beta_mode_enabled = AppSetting.beta_mode_enabled?
    process_enabled_cache.each do |feature_slug, enabled, experimental|
      cache[feature_slug.to_s] = effective_enabled_value?(enabled: enabled, experimental: experimental, beta_mode_enabled: beta_mode_enabled)
    end
    cache[ENABLED_CACHE_LOADED_KEY] = true
  end
  private_class_method :load_enabled_cache!

  def self.process_enabled_cache
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    PROCESS_CACHE_MUTEX.synchronize do
      if defined?(@process_enabled_cache) &&
          @process_enabled_cache &&
          @process_enabled_cache_expires_at.to_f > now
        return @process_enabled_cache
      end

      @process_enabled_cache = pluck(:slug, :enabled, :experimental)
      @process_enabled_cache_expires_at = now + process_cache_ttl.to_f
      @process_enabled_cache
    end
  end
  private_class_method :process_enabled_cache

  def self.effective_enabled_value?(enabled:, experimental:, beta_mode_enabled:)
    enabled == true && (beta_mode_enabled || experimental != true)
  end
  private_class_method :effective_enabled_value?

  def self.clear_enabled_cache!(slug = nil)
    cache = Current.feature_enabled_cache
    if cache
      if slug
        cache.delete(slug.to_s)
        cache.delete(ENABLED_CACHE_LOADED_KEY)
      else
        cache.clear
      end
    end

    PROCESS_CACHE_MUTEX.synchronize do
      @process_enabled_cache = nil
      @process_enabled_cache_expires_at = nil
    end
  end

  def self.chat_speech_to_text_enabled?
    enabled?(:chat_speech_to_text)
  end

  def self.coding_mode_enabled?
    enabled?(:coding_mode)
  end

  def self.local_mode_enabled?
    enabled?(:local_mode)
  end

  def self.operational_log_indexing_enabled?
    enabled?(:operational_log_indexing)
  end

  def self.browser_error_auto_reports_enabled?
    enabled?(:browser_error_auto_reports)
  end

  def self.chat_context_compaction_enabled?
    enabled?(:chat_context_compaction)
  end

  def self.landing_validation_prefetch_enabled?
    enabled?(:landing_validation_prefetch)
  end

  def self.grader_fanout_overlay_enabled?
    enabled?(:grader_fanout_overlay)
  end

  def self.distributed_workflow_dag_enabled?(repository = nil)
    return false unless enabled?(:distributed_workflow_dag)
    return true if repository.nil?

    repository.distributed_workflow_dag_enabled?
  end

  def self.epicless_job_bundling_enabled?
    enabled?(:epicless_job_bundling)
  end

  def self.early_epic_dependency_execution_enabled?
    enabled?(:early_epic_dependency_execution)
  end

  # Worker-local persistent MCP sidecar daemon. On by default; when disabled,
  # PersistentMcpDaemon.start refuses to boot and workflow/chat agents keep
  # using the existing per-run/per-session stdio sidecars (Mcp::Sidecar).
  def self.persistent_mcp_sidecar_enabled?
    enabled?(:persistent_mcp_sidecar)
  end

  def self.per_spawn_resource_limits_enabled?
    enabled?(:per_spawn_resource_limits)
  end

  # Emergency-land escape hatch for Coding Mode. A second, explicit opt-in
  # layered on top of coding_mode_enabled? itself -- emergency land skips
  # Syrus's own grader/adversarial-review/visual-review pipeline, which is
  # materially higher risk than a normal Coding Mode handoff, so it must
  # not be reachable just because Coding Mode is on.
  def self.emergency_land_enabled?
    enabled?(:emergency_land)
  end

  # Rollout gate for creating new unland operations. Existing rollback Jobs and
  # unland Workflows are never gated by this flag.
  def self.unlanding_enabled?
    enabled?(:unlanding)
  end

  def self.landing_lanes_enabled?
    enabled?(:landing_lanes)
  end

  def self.execution_request_assertions_enabled?
    enabled?(:execution_request_assertions)
  end

  def self.coworker_connected_accounts_enabled?
    enabled?(:coworker_connected_accounts)
  end

  def self.coworker_custom_environments_enabled?
    enabled?(:coworker_custom_environments)
  end

  def effective_enabled?
    enabled? && (AppSetting.beta_mode_enabled? || !experimental?)
  end

  def behavior
    return @behavior if defined?(@behavior_slug) && @behavior_slug == slug

    @behavior_slug = slug
    @behavior = Feature::Behavior.for(self)
  end

  private

  def beta_mode_enabled_when_enabling_experimental
    return unless enabled?
    return unless will_save_change_to_enabled?
    return unless experimental?
    return if AppSetting.beta_mode_enabled?

    errors.add(:enabled, "requires beta mode for beta or experimental features")
  end

  def feature_behavior_allows_enablement = behavior.validate_enablement

  def clear_request_enabled_cache
    self.class.clear_enabled_cache!(slug)
    Current.performance_logging_enabled = nil if slug == "performance_logging"
    Current.operational_log_indexing_enabled = nil if slug == "operational_log_indexing"
  end
end
