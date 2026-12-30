require "set"

module WorkUnits
  class Ownership
    ACTIVE_STATES = %w[queued blocked running].freeze
    RUNNABLE_STATES = %w[queued running].freeze
    ACTIVE_PRIORITY_ORDER_SQL = "CASE work_units.state WHEN 'running' THEN 0 WHEN 'queued' THEN 1 ELSE 2 END, work_units.created_at DESC, work_units.id DESC".freeze
    BLOCKED_PRIORITY_ORDER_SQL = "work_units.updated_at DESC, work_units.id DESC".freeze
    ActiveWork = Data.define(:kind, :workflow, :work_unit)

    class JobSnapshot
      attr_reader :job_ids

      def initialize(job_ids:, members:, active_landing_lane_work_unit_ids:)
        @job_ids = job_ids
        @members = members
        @active_landing_lane_work_unit_ids = active_landing_lane_work_unit_ids
      end

      def runnable_job_ids(kinds: nil)
        job_ids_for(states: RUNNABLE_STATES, kinds: kinds).to_set
      end

      def running_job_ids(kinds: nil)
        job_ids_for(states: "running", kinds: kinds).to_set
      end

      def running_workflows_by_job_id
        members.each_with_object({}) do |member, workflows|
          unit = member.work_unit
          workflows[member.job_id] ||= unit.workflow if unit.running? && unit.workflow
        end
      end

      def blocked_job_ids(kinds: nil, include_landing: false, reasons: nil)
        blocked_units(kinds: kinds, include_landing: include_landing, reasons: reasons)
          .map(&:job_id)
          .to_set
      end

      def active_trigger_kinds_by_job_id
        first_unit_by_job_id.transform_values { |unit| unit.workflow&.trigger_kind || unit.kind }
      end

      def active_repair_work_by_job_id
        repair_kinds = WorkDefinitions.active_repair_work_kinds.map(&:to_s).to_set
        first_unit_by_job_id(kinds: repair_kinds).transform_values do |unit|
          ActiveWork.new(kind: unit.kind, workflow: unit.workflow, work_unit: unit)
        end
      end

      def active_landing_work_by_job_id
        landing_kinds = WorkDefinitions.landing_lock_kinds.map(&:to_s).to_set
        first_unit_by_job_id(kinds: landing_kinds).transform_values do |unit|
          ActiveWork.new(kind: unit.kind, workflow: unit.workflow, work_unit: unit)
        end
      end

      def active_landing_lane_job_ids
        members.filter_map do |member|
          member.job_id if active_landing_lane_work_unit_ids.include?(member.work_unit_id)
        end.to_set
      end

      private

      attr_reader :members, :active_landing_lane_work_unit_ids

      def job_ids_for(states:, kinds:)
        allowed_states = Array(states).map(&:to_s).to_set
        allowed_kinds = Array(kinds).map(&:to_s).presence&.to_set
        members.filter_map do |member|
          unit = member.work_unit
          next unless allowed_states.include?(unit.state)
          next if allowed_kinds && !allowed_kinds.include?(unit.kind)
          next if block_given? && !yield(unit)

          member.job_id
        end.uniq
      end

      def blocked_units(kinds:, include_landing:, reasons: nil)
        allowed_kinds = Array(kinds).map(&:to_s).presence&.to_set
        allowed_reasons = Array(reasons).map(&:to_s).presence&.to_set
        landing_kinds = WorkDefinitions.landing_lock_kinds.map(&:to_s).to_set unless include_landing
        members.filter_map do |member|
          unit = member.work_unit
          next unless unit.state == "blocked"
          next if allowed_kinds && !allowed_kinds.include?(unit.kind)
          next if allowed_reasons && !allowed_reasons.include?(unit.blocked_reason.to_s)
          next if landing_kinds&.include?(unit.kind)

          member
        end
      end

      def first_unit_by_job_id(kinds: nil)
        allowed_kinds = Array(kinds).map(&:to_s).presence&.to_set
        members.each_with_object({}) do |member, result|
          next if result.key?(member.job_id)

          unit = member.work_unit
          next if allowed_kinds && !allowed_kinds.include?(unit.kind)

          result[member.job_id] = unit
        end
      end
    end

    def self.snapshot_for_job_ids(job_ids)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      return JobSnapshot.new(job_ids: [], members: [], active_landing_lane_work_unit_ids: Set.new) if ids.empty?

      members = active_unit_members_for_job_ids(ids)
        .order(active_priority_order)
        .to_a

      active_landing_lane_work_unit_ids = WorkUnitLock.active
        .joins(:work_unit)
        .where(work_unit_id: members.map(&:work_unit_id))
        .where(work_units: { kind: WorkDefinitions.landing_lock_kinds })
        .where("lock_key LIKE ?", "landing:repository:%")
        .distinct
        .pluck(:work_unit_id)
        .to_set

      JobSnapshot.new(
        job_ids: ids,
        members: members,
        active_landing_lane_work_unit_ids: active_landing_lane_work_unit_ids
      )
    end

    def self.active_for_job?(job)
      active_job_ids([ job.id ]).include?(job.id)
    end

    def self.retained_locks_for_job?(job)
      member_unit_ids = WorkUnitMember.where(job_id: job.id).select(:work_unit_id)
      scoped_unit_ids = WorkUnit.where(scope_type: "job", scope_id: job.id).select(:id)
      WorkUnitLock.active
        .where(work_unit_id: member_unit_ids)
        .or(WorkUnitLock.active.where(work_unit_id: scoped_unit_ids))
        .exists?
    end

    def self.active_for_job_kind?(job, kinds)
      active_job_ids([ job.id ], kinds: kinds).include?(job.id)
    end

    def self.active_for_epic?(epic, kinds: nil)
      return false unless epic

      active_units_for_epic(epic, kinds: kinds).any?
    end

    def self.active_for_lock_key?(lock_key, kinds: nil)
      active_unit_for_lock_key(lock_key, kinds: kinds).present?
    end

    def self.active_ci_failure_blocking_unit_for_job(job)
      active_units_for_job(job).find { |unit| unit.definition.blocks_ci_failure? }
    end

    def self.ci_failure_blocked_for_job?(job)
      active_ci_failure_blocking_unit_for_job(job).present?
    end

    def self.active_repair_work_by_job_id(job_ids)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      return {} if ids.empty?

      repair_kinds = WorkDefinitions.active_repair_work_kinds
      result = active_units_by_job_id(ids, kinds: repair_kinds).transform_values do |unit|
        ActiveWork.new(kind: unit.kind, workflow: unit.workflow, work_unit: unit)
      end
    end

    def self.active_repair_work_for_job(job)
      return nil unless job

      active_repair_work_by_job_id([ job.id ])[job.id]
    end

    def self.active_landing_work_by_job_id(job_ids)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      return {} if ids.empty?

      landing_kinds = WorkDefinitions.landing_lock_kinds
      active_units_by_job_id(ids, kinds: landing_kinds).transform_values do |unit|
        ActiveWork.new(kind: unit.kind, workflow: unit.workflow, work_unit: unit)
      end
    end

    def self.active_landing_work_for_job(job)
      return nil unless job

      active_landing_work_by_job_id([ job.id ])[job.id]
    end

    def self.active_unit_for_lock_key(lock_key, kinds: nil)
      key = lock_key.to_s
      return nil if key.blank?

      scope = WorkUnit
        .joins(:work_unit_locks)
        .where(state: ACTIVE_STATES, work_unit_locks: { lock_key: key, released_at: nil })
      scope = scope.where(kind: Array(kinds).map(&:to_s)) if kinds.present?
      # Sort ids only, then load the row: sorting whole rows drags their JSON
      # columns through MySQL's sort buffer, and a large blocked_details made
      # this fail with "Out of sort memory" on every recheck.
      id = scope.order(created_at: :desc, id: :desc).limit(1).pluck(:id).first
      id && WorkUnit.includes(:workflow).find_by(id: id)
    end

    def self.active_units_for_lock_keys(lock_keys, kinds: nil)
      keys = Array(lock_keys).map(&:to_s).reject(&:blank?).uniq
      return {} if keys.empty?

      scope = WorkUnitLock
        .joins(:work_unit)
        .where(lock_key: keys, released_at: nil, work_units: { state: ACTIVE_STATES })
      scope = scope.where(work_units: { kind: Array(kinds).map(&:to_s) }) if kinds.present?

      # As above: sort narrow columns, then load the owners by id.
      owner_ids = scope.order("work_units.created_at DESC, work_units.id DESC")
        .pluck(:lock_key, :work_unit_id)
        .each_with_object({}) { |(lock_key, unit_id), ids| ids[lock_key] ||= unit_id }
      units = WorkUnit.includes(:workflow).where(id: owner_ids.values.uniq).index_by(&:id)
      owner_ids.transform_values { |unit_id| units[unit_id] }.compact
    end

    def self.nonblocking_main_branch_repair_repository_lock?(owner, lock_key)
      return false unless owner&.kind == "main_branch_repair"

      match = lock_key.to_s.match(/\Arepository:(\d+)\z/)
      return false unless match

      repository = owner.repository || Repository.find_by(id: match[1])
      repository.present? && !repository.main_branch_repair_blocks_work?
    end

    # The first lock key in `keys` that another active WorkUnit already holds,
    # as [key, owner] -- the question WorkUnits::Launcher#create_lock! is about
    # to ask, so a caller can report the answer instead of discovering it as a
    # LockConflict it has nowhere to put. Skips the keys the launcher itself
    # lets through.
    def self.blocking_lock_owner(keys)
      Array(keys).each do |key|
        owner = active_unit_for_lock_key(key)
        next unless owner
        next if nonblocking_main_branch_repair_repository_lock?(owner, key)

        return [ key, owner ]
      end

      nil
    end

    def self.active_unit_for_dedup_key(dedup_key)
      key = dedup_key.to_s
      return nil if key.blank?

      WorkUnit
        .where(active_dedup_key: key)
        .includes(:workflow)
        .order(created_at: :desc, id: :desc)
        .first
    end

    def self.active_job_ids(job_ids, kinds: nil)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      return Set.new if ids.empty?

      active_units_by_job_id(ids, kinds: kinds).keys.to_set
    end

    def self.all_active_job_ids(kinds: nil)
      all_active_unit_job_ids(kinds: kinds).to_set
    end

    def self.runnable_job_ids(job_ids, kinds: nil)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      return Set.new if ids.empty?

      runnable_unit_job_ids(ids, kinds: kinds).to_set
    end

    def self.all_runnable_job_ids(kinds: nil)
      runnable_unit_job_ids(nil, kinds: kinds).to_set
    end

    def self.active_workflow_ids(job_ids = nil, kinds: nil, agent_provider: nil, states: ACTIVE_STATES)
      unit_workflow_ids(job_ids, kinds: kinds, agent_provider: agent_provider, states: states).to_set
    end

    def self.active_workflow_count(job_ids = nil, kinds: nil, agent_provider: nil, states: ACTIVE_STATES)
      active_workflow_ids(job_ids, kinds: kinds, agent_provider: agent_provider, states: states).size
    end

    def self.active_workflows_by_job_id(job_ids, kinds: nil, agent_provider: nil, states: ACTIVE_STATES)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      return {} if ids.empty?

      unit_scope = WorkUnitMember
        .joins(work_unit: :workflow)
        .where(job_id: ids, work_units: { state: Array(states).map(&:to_s) })
      unit_scope = unit_scope.where(work_units: { kind: Array(kinds).map(&:to_s) }) if kinds.present?
      unit_scope = unit_scope.where(workflows: { agent_provider: agent_provider.to_s }) if agent_provider.present?

      rows = unit_scope
        .order(active_priority_order)
        .pluck("work_unit_members.job_id", "work_units.workflow_id")

      workflow_ids = rows.map(&:second).compact.uniq
      workflows_by_id = Workflow.where(id: workflow_ids).index_by(&:id)

      rows.each_with_object({}) do |(job_id, workflow_id), result|
        workflow = workflows_by_id[workflow_id]
        next unless workflow

        result[job_id] ||= workflow
      end
    end

    def self.active_trigger_kinds_by_job_id(job_ids)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      return {} if ids.empty?

      units = active_units_by_job_id(ids)
      units.transform_values { |unit| unit.workflow&.trigger_kind || unit.kind }
    end

    def self.active_trigger_kind_lists_by_job_id(job_ids)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      return {} if ids.empty?

      result = Hash.new { |hash, key| hash[key] = [] }
      WorkUnitMember
        .joins(:work_unit)
        .left_outer_joins(work_unit: :workflow)
        .where(job_id: ids, work_units: { state: ACTIVE_STATES })
        .pluck("work_unit_members.job_id", "work_units.kind", "workflows.trigger_kind")
        .each do |job_id, unit_kind, workflow_trigger_kind|
          result[job_id] << (workflow_trigger_kind.presence || unit_kind)
        end

      result.transform_values { |trigger_kinds| trigger_kinds.compact.map(&:to_s).uniq }
    end

    def self.active_unit_kind_lists_by_job_id(job_ids)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      return {} if ids.empty?

      result = Hash.new { |hash, key| hash[key] = [] }
      WorkUnitMember
        .joins(:work_unit)
        .where(job_id: ids, work_units: { state: ACTIVE_STATES })
        .pluck("work_unit_members.job_id", "work_units.kind")
        .each do |job_id, unit_kind|
          result[job_id] << unit_kind
        end

      result.transform_values { |unit_kinds| unit_kinds.compact.map(&:to_s).uniq }
    end

    def self.active_units_by_job_id(job_ids, kinds: nil)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      return {} if ids.empty?

      active_unit_members_for_job_ids(ids, kinds: kinds)
        .order(active_priority_order)
        .each_with_object({}) do |member, result|
          result[member.job_id] ||= member.work_unit
        end
    end

    def self.active_units_for_job(job, kinds: nil)
      return [] unless job

      active_unit_members_for_job_ids([ job.id ], kinds: kinds)
        .order(active_priority_order)
        .map(&:work_unit)
        .uniq
    end

    def self.blocked_for_job?(job, kinds: nil, include_landing: false, reasons: nil)
      return false unless job

      blocked_job_ids([ job&.id ], kinds: kinds, include_landing: include_landing, reasons: reasons).include?(job.id)
    end

    def self.blocked_job_count(job_scope, kinds: nil, include_landing: false)
      blocked_unit_job_ids_scope(kinds: kinds, include_landing: include_landing)
        .where(job_id: job_scope)
        .distinct
        .count(:job_id)
    end

    def self.blocked_job_ids(job_ids, kinds: nil, include_landing: false, reasons: nil)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      return Set.new if ids.empty?

      blocked_unit_job_ids_scope(kinds: kinds, include_landing: include_landing, reasons: reasons)
        .where(job_id: ids)
        .distinct
        .pluck(:job_id)
        .to_set
    end

    def self.all_blocked_job_ids(kinds: nil, include_landing: false, reasons: nil)
      blocked_unit_job_ids_scope(kinds: kinds, include_landing: include_landing, reasons: reasons)
        .distinct
        .pluck(:job_id)
        .to_set
    end

    # The blocked WorkUnits themselves (not just their job ids), for
    # surfaces that need the reason, details and `blocked_at` -- e.g. the
    # Job timeline's block events. Landing units are included: a Job
    # stalled behind the landing queue is just as stopped as any other.
    def self.blocked_units_for_job(job)
      return [] unless job

      blocked_unit_job_ids_scope(include_landing: true)
        .where(job_id: job.id)
        .includes(:work_unit)
        .map(&:work_unit)
        .uniq
    end

    def self.blocked_data_by_job_id(job_ids, kinds: nil, include_landing: false)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      return {} if ids.empty?

      blocked_unit_job_ids_scope(kinds: kinds, include_landing: include_landing)
        .where(job_id: ids)
        .includes(work_unit: { workflow: { job: :repository } })
        .order(blocked_priority_order)
        .each_with_object({}) do |member, result|
          next if result.key?(member.job_id)

          unit = member.work_unit
          details = unit.blocked_details.presence
          reason = details.to_h["start_blocked_reason"].presence || unit.blocked_reason.presence
          next unless reason
          next unless StartBlock.current_reason?(unit.workflow, reason)

          result[member.job_id] = {
            reason: reason,
            at: unit.updated_at&.iso8601,
            next_check_at: unit.blocked_until&.iso8601,
            count: nil,
            details: details
          }
        end
    end

    def self.blocked_unit_job_ids_scope(kinds: nil, include_landing: false, reasons: nil)
      scope = WorkUnitMember.joins(:work_unit).where(work_units: { state: "blocked" })
      scope = scope.where(work_units: { kind: Array(kinds).map(&:to_s) }) if kinds.present?
      scope = scope.where.not(work_units: { kind: WorkDefinitions.landing_lock_kinds }) unless include_landing
      scope = scope.where(work_units: { blocked_reason: Array(reasons).map(&:to_s) }) if reasons.present?
      scope
    end

    def self.active_unit_members_for_job_ids(job_ids, kinds: nil, states: ACTIVE_STATES)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      return WorkUnitMember.none if ids.empty?

      scope = WorkUnitMember
        .joins(:work_unit)
        .includes(work_unit: :workflow)
        .where(job_id: ids, work_units: { state: Array(states).map(&:to_s) })
      scope = scope.where(work_units: { kind: Array(kinds).map(&:to_s) }) if kinds.present?
      scope
    end

    def self.active_priority_order
      Arel.sql(ACTIVE_PRIORITY_ORDER_SQL)
    end

    def self.blocked_priority_order
      Arel.sql(BLOCKED_PRIORITY_ORDER_SQL)
    end

    def self.active_units_for_epic(epic, kinds: nil)
      return [] unless epic

      epic_scoped = WorkUnit.where(state: ACTIVE_STATES, scope_type: "epic", scope_id: epic.id)
      member_scoped = WorkUnit
        .joins(:work_unit_members)
        .where(
          state: ACTIVE_STATES,
          work_unit_members: {
            job_id: Job.where(epic_id: epic.id).select(:id)
          }
        )

      scope = WorkUnit
        .where(id: epic_scoped.select(:id))
        .or(WorkUnit.where(id: member_scoped.select(:id)))
        .includes(:workflow)
      scope = scope.where(kind: Array(kinds).map(&:to_s)) if kinds.present?
      scope.order(:created_at, :id).to_a.uniq(&:id)
    end

    def self.all_active_unit_job_ids(kinds: nil)
      scope = WorkUnitMember.joins(:work_unit).where(work_units: { state: ACTIVE_STATES })
      scope = scope.where(work_units: { kind: Array(kinds).map(&:to_s) }) if kinds.present?
      scope.distinct.pluck(:job_id)
    end

    def self.runnable_unit_job_ids(job_ids, kinds: nil)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      scope = WorkUnitMember.joins(:work_unit).where(work_units: { state: RUNNABLE_STATES })
      scope = scope.where(job_id: ids) if ids.any?
      scope = scope.where(work_units: { kind: Array(kinds).map(&:to_s) }) if kinds.present?
      scope.distinct.pluck(:job_id)
    end

    def self.running_unit_job_ids(job_ids, kinds: nil)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      scope = WorkUnitMember.joins(:work_unit).where(work_units: { state: "running" })
      scope = scope.where(job_id: ids) if ids.any?
      scope = scope.where(work_units: { kind: Array(kinds).map(&:to_s) }) if kinds.present?
      scope.distinct.pluck(:job_id)
    end

    def self.unit_workflow_ids(job_ids = nil, kinds: nil, agent_provider: nil, states: ACTIVE_STATES)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      scope = WorkUnit.joins(:workflow).where(state: Array(states).map(&:to_s))
      scope = scope.joins(:work_unit_members).where(work_unit_members: { job_id: ids }) if ids.any?
      scope = scope.where(kind: Array(kinds).map(&:to_s)) if kinds.present?
      scope = scope.where(workflows: { agent_provider: agent_provider.to_s }) if agent_provider.present?
      scope.distinct.pluck(:workflow_id)
    end

    def self.workflow_states(states)
      Array(states).map(&:to_s) & %w[queued running]
    end
  end
end
