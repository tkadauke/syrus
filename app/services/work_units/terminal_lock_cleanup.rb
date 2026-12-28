module WorkUnits
  class TerminalLockCleanup
    Result = Data.define(:status, :work_unit, :eligibility, :mutation_count)

    def self.call(work_unit:, dry_run: false, lock_keys: nil) = new(work_unit, dry_run:).call(lock_keys:)

    def initialize(work_unit, dry_run:)
      @work_unit = work_unit
      @dry_run = dry_run
    end

    def call(lock_keys: nil)
      WorkUnit.transaction do
        # Ancestry first, top down (NY40): retiring rolls up to the Job.
        Lineage.lock!(work_unit)
        work_unit.reload(lock: true)
        eligibility = RepairPreflight.terminal_work_unit(work_unit: work_unit, locked: true, stale_only: lock_keys.present?)
        if lock_keys && !eligibility.facts.fetch(:lock_keys).intersect?(lock_keys)
          raise RepairEligibility::Ineligible, I18n.t("repairs.availability.no_stale_lock")
        end
        return Result.new(status: eligibility.status, work_unit: work_unit, eligibility: eligibility, mutation_count: 0) if dry_run || eligibility.noop?
        eligibility.ensure_eligible!

        count = eligibility.affected_ids.fetch(:lock_ids).size
        if work_unit.terminal?
          work_unit.work_unit_locks.active.lock.each(&:release!)
        else
          work_unit.update!(preemption_reason: "terminal_workflow_lock_cleanup")
          work_unit.mark_terminal!(:cancelled)
          count += 1
        end
        Result.new(status: "applied", work_unit: work_unit, eligibility: eligibility, mutation_count: count)
      end
    end

    private

    attr_reader :work_unit, :dry_run
  end
end
