module WorkUnits
  module Gates
    class ManualPause
      REASON = "manual_pause"

      def self.call(work_unit, **context) = new(work_unit, **context).call

      def initialize(work_unit, step: nil)
        @work_unit = work_unit
        @step = step
      end

      # A Job paused by hand pauses every unit of its Workflow, including one
      # created after the pause: JobManualPause.pause! only flags the units
      # active at that moment. StepDispatcher.manually_paused? reads both, and
      # so must this gate -- otherwise the Scheduler resumes the unit the
      # dispatcher just blocked, and a paused rebase keeps a rebase slot.
      def call
        return GateResult.pass unless work_unit.pause_requested? || job_manually_paused?

        GateResult.block(
          reason: REASON,
          details: details
        )
      end

      private

      attr_reader :work_unit, :step

      def job_manually_paused?
        work_unit.workflow&.job&.manual_paused? || false
      end

      def details
        payload = { "pause_requested" => true }
        return payload unless step

        payload.merge(
          "phase_step_id" => step.id,
          "phase_step_kind" => step.kind,
          "phase_step_position" => step.position
        )
      end
    end
  end
end
