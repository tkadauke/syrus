module LandingFailureCode
  LEGACY_START_BLOCKER_PREFIX = "landing start blocked:".freeze
  INFRASTRUCTURE_BLOCKER = "infrastructure_blocker".freeze
  TRANSIENT_BLOCKER = "transient_blocker".freeze
  REBASE_CAP_REACHED = "rebase_cap_reached".freeze
  MERGE_TRAIN_REBUILD_REQUIRED = "merge_train_rebuild_required".freeze
  LANDING_START_BLOCKED = "landing_start_blocked".freeze
  ATTRIBUTABLE_FAILURE = "attributable_failure".freeze
  NO_CAPABLE_WORKER = "no_capable_worker".freeze

  class Base
    def self.code(value = nil)
      return @code = value.to_s if value

      @code
    end

    def code = self.class.code
    def pause_landing? = false
    def defer_landing? = false
    def skip_merge_train_cooldown? = false
    def landing_start_blocker? = false
    def merge_train_rebuild_required? = false
    def attributable_failure? = false
    def capability_hold? = false
  end

  class InfrastructureBlocker < Base
    code INFRASTRUCTURE_BLOCKER

    def pause_landing? = true
    def defer_landing? = true
  end

  class TransientBlocker < Base
    code TRANSIENT_BLOCKER

    def defer_landing? = true
  end

  class RebaseCapReached < Base
    code REBASE_CAP_REACHED

    def defer_landing? = true
  end

  class MergeTrainRebuildRequired < Base
    code MERGE_TRAIN_REBUILD_REQUIRED

    def defer_landing? = true
    def skip_merge_train_cooldown? = true
    def merge_train_rebuild_required? = true
  end

  class LandingStartBlocked < Base
    code LANDING_START_BLOCKED

    def defer_landing? = true
    def skip_merge_train_cooldown? = true
    def landing_start_blocker? = true
  end

  # A landing step could not be placed on any live worker. The landing fails
  # rather than parking in flight (which would surrender the landing slot
  # while still mid-landing), keeps its approval, and is held -- not
  # re-launched -- until a worker with the recorded capabilities is live
  # (LandingCapabilityHold). The hold replaces the time-based train cooldown.
  class NoCapableWorker < Base
    code NO_CAPABLE_WORKER

    def defer_landing? = true
    def skip_merge_train_cooldown? = true
    def capability_hold? = true
  end

  class AttributableFailure < Base
    code ATTRIBUTABLE_FAILURE

    def attributable_failure? = true
  end

  CLASSES = [
    InfrastructureBlocker,
    TransientBlocker,
    RebaseCapReached,
    MergeTrainRebuildRequired,
    LandingStartBlocked,
    NoCapableWorker,
    AttributableFailure
  ].freeze
  BY_CODE = CLASSES.index_by(&:code).freeze
  PROBLEM_CODE_ALIASES = {
    "disk_full" => INFRASTRUCTURE_BLOCKER,
    "storage_unavailable" => TRANSIENT_BLOCKER,
    "timeout" => TRANSIENT_BLOCKER,
    "workspace_clone_timeout" => TRANSIENT_BLOCKER,
    "worker_died" => TRANSIENT_BLOCKER,
    "worker_died_under_resource_pressure" => TRANSIENT_BLOCKER,
    "database_lock" => TRANSIENT_BLOCKER
  }.freeze

  module_function

  def resolve(code)
    BY_CODE[code.to_s]&.new
  end

  def fetch(code)
    resolve(code) || raise(ArgumentError, "unknown landing failure code=#{code.inspect}")
  end

  def values = BY_CODE.keys.freeze

  def pausing_codes = CLASSES.select { |klass| klass.new.pause_landing? }.map(&:code)

  # A declared Problem decides the landing outcome on its own: retryable ones
  # defer (TRANSIENT_BLOCKER) and every other one is the change's fault
  # (ATTRIBUTABLE_FAILURE) unless it is named above or aliased. The reason text
  # is never consulted, so a grader failure whose output mentions a rate limit
  # still fails the landing.
  def from_problem(problem)
    return unless problem

    resolve(PROBLEM_CODE_ALIASES.fetch(problem.code, problem.code)) ||
      resolve(problem.retryable? ? TRANSIENT_BLOCKER : ATTRIBUTABLE_FAILURE)
  end
end
