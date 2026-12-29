module Repairs
  class JobOperation
    CLOSURES = { "close_no_change" => "not_needed", "abandon" => "cancelled" }.freeze
    OPERATIONS = (CLOSURES.keys + %w[hold release_lock]).freeze
    RELEASE_CONDITION = "manual_unpause".freeze

    def self.call(job:, operation:, user:, origin:, work_unit_id: nil, note: nil, metadata: {}, references: [])
      new(job, user, origin).call(operation, work_unit_id:, note:, metadata:, references:)
    end

    def self.with_execution_lock(job, user)
      Job.transaction do
        Lineage.lock_active_work!(job)
        job.reload(lock: true)
        unless JobPolicy.new(user, job).manage_execution?
          raise PendingActions::PreconditionMoot.new(I18n.t("repairs.availability.execution_forbidden"), reason_code: "execution_forbidden")
        end

        yield
      end
    end

    def initialize(job, user, origin)
      @job = job
      @user = user
      @origin = origin
    end

    def call(operation, work_unit_id:, note:, metadata:, references:)
      refuse!(:not_applicable) unless OPERATIONS.include?(operation)
      return release_lock(work_unit_id) if operation == "release_lock"

      self.class.with_execution_lock(job, user) do
        availability = Availability.new(job)
        entry = availability.public_send(operation)
        refuse!(entry.reason_code) unless entry.available?
        if operation == "hold"
          JobManualPause.pause!(job, by_user: user)
          record!(operation, availability.hold_reason, release_condition: RELEASE_CONDITION)
        else
          reason = CLOSURES.fetch(operation)
          actor = { "actor_type" => "human", "actor_id" => user.id, "via" => origin }.merge(metadata)
          StateTransition.with_source("operator", user:, reason:, metadata: actor) do
            job.cancel_active_execution!
            job.close_with_reason!(reason, note:, references:)
          end
        end
        job
      end
    end

    private

    attr_reader :job, :user, :origin

    def release_lock(work_unit_id)
      refuse!(:no_stale_lock) unless JobPolicy.new(user, job).administer?
      availability = Availability.new(job)
      unit = availability.releasable_unit
      refuse!(:no_stale_lock) unless unit && unit.id == Integer(work_unit_id, exception: false)

      WorkUnit.transaction do
        result = WorkUnits::TerminalLockCleanup.call(work_unit: unit, lock_keys: availability.relevant_lock_keys)
        refuse!(:no_stale_lock) unless result.status == "applied"
        record!("release_lock", "inactive_holder", work_unit_id: unit.id, lock_ids: result.eligibility.affected_ids[:lock_ids])
        job
      end
    rescue RepairEligibility::Ineligible, ActiveRecord::RecordNotFound
      refuse!(:no_stale_lock)
    end

    def record!(operation, reason, **evidence)
      job.recovery_interventions.create!(
        action: operation, actor_type: "human", actor_id: user.id, actor_display: user.display_name,
        origin:, recovery_kind: reason, recovery_mode: operation, reason:, failure_evidence: evidence, performed_at: Time.current
      )
    end

    def refuse!(code)
      raise PendingActions::PreconditionMoot.new(I18n.t("repairs.availability.#{code}", default: I18n.t("repairs.availability.unavailable")), reason_code: code)
    end
  end
end
