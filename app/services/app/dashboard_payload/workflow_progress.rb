module App
  class DashboardPayload
    class WorkflowProgress
      GRADERS = %w[grader preflight_grader].freeze
      FANOUTS = %w[grader_fanout preflight_grader_fanout].freeze
      COLLECTORS = %w[grader_collect preflight_grader_collect].freeze
      GRADING = (GRADERS + FANOUTS + COLLECTORS + %w[grade]).freeze

      Row = Data.define(:id, :kind, :state, :loop_id, :iteration, :retired, :retry_of_id) do
        def active? = state.in?(%w[running awaiting_answer])
        def resolved? = state.in?(%w[succeeded skipped])
        def pending? = state == "queued"
        def grading? = GRADING.include?(kind)
        def collector? = COLLECTORS.include?(kind) || kind == "grade"
      end

      def self.for_workflows(workflows)
        ids = workflows.select(&:running?).map(&:id).uniq
        return {} if ids.empty?

        # Preflight infrastructure retries create new rows in the same iteration.
        # Manual restarts leave the entire replaced loop in place.
        retry_of_id = Arel.sql("CAST(JSON_EXTRACT(details, '$.retry_of_step_id') AS SIGNED)")
        retired = Arel.sql("CASE WHEN JSON_EXTRACT(details, '$.retry_until_barrier_superseded') = TRUE THEN 1 ELSE 0 END")
        rows = Step.where(workflow_id: ids)
          .where.not(state: "cancelled")
          .where("COALESCE(JSON_EXTRACT(details, '$.superseded_by_manual_grade_loop_restart'), 0) = 0")
          .where("state != 'failed' OR COALESCE(JSON_EXTRACT(details, '$.try_branch_expanded'), 0) = 0")
          .order(:workflow_id, :position, :id)
          .pluck(:workflow_id, :id, :kind, :state, :loop_id, :iteration, retired, retry_of_id)
        rows.group_by(&:first).transform_values do |records|
          new(records.map { |_, *fields| Row.new(*fields) }).summary
        end
      end

      def initialize(rows)
        @rows = rows
      end

      def summary
        phases = top_level_phases
        unresolved = phases.reject { |phase| resolved?(phase) }
        current = unresolved.find { |phase| phase.any?(&:active?) }
        # Between a failed collect and insertion of the repair, a queued
        # continuation is still gated. Never announce it as the next step.
        current ||= unresolved.first if unresolved.any? { |phase| phase.any?(&:pending?) }
        return unless current
        return unless current.any? { |row| row.active? || row.pending? || row.grading? }

        completed = phases.size - unresolved.size

        grading = current.any?(&:grading?)
        result = { step: grading ? "grade_loop" : current.first.kind, completed:, total: phases.size }
        grading ? result.merge(grading_detail(current)) : result
      end

      private

      # Only a grading loop absorbs subsequent repair iterations. In the
      # first iteration the agent and any format/generate steps stand alone.
      # Standalone fanouts without loop IDs are delimited by chain order.
      def top_level_phases
        grade_loops = @rows.filter_map { |row| row.loop_id if row.grading? }.to_set
        anonymous = 0
        @rows.group_by.with_index do |row, index|
          if row.loop_id && grade_loops.include?(row.loop_id) && (row.grading? || row.iteration > 1)
            [ :loop, row.loop_id ]
          elsif row.grading?
            anonymous += 1 if FANOUTS.include?(row.kind) || row.kind == "grade"
            [ :fanout, anonymous ]
          else
            [ :step, index ]
          end
        end.values.map do |phase|
          next phase if phase.one?

          # An older attempt can retain queued descendants after a retry.
          latest = phase.map(&:iteration).max
          phase.select { |row| row.iteration == latest }
        end
      end

      def resolved?(phase)
        return phase.first.resolved? unless phase.any?(&:grading?)

        collector = phase.reverse_each.find(&:collector?)
        return false unless collector

        # Workflow#uncleared_retry_until_barrier? still gates on a skipped
        # collector unless the skip explicitly retired that barrier.
        if collector.loop_id && collector.state == "skipped" && Step::Kind.fetch(collector.kind).fail_policy == :loop_iteration
          return collector.retired == 1
        end

        collector.resolved?
      end

      def grading_detail(phase)
        current = phase.find(&:active?) || phase.find(&:pending?)
        # A check-only rerun may execute Format or Generate without a repair agent.
        if current && !current.grading? && Step::Kind.fetch(current.kind).agentic
          return { repair_round: current.iteration - 1 }
        end

        superseded = phase.filter_map(&:retry_of_id).to_set
        graders = phase.select { |row| GRADERS.include?(row.kind) && !superseded.include?(row.id) }
        return {} if graders.empty?

        { graders: { completed: graders.count { |row| row.resolved? || row.state == "failed" }, total: graders.size } }
      end
    end
  end
end
