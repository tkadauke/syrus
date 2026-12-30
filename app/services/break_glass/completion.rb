module BreakGlass
  class Completion
    CODE = "break_glass_invalid_state".freeze

    # Called inside the terminal transition. The WorkUnit release and this
    # decision become visible together, before the next automatic sweep.
    def self.call(workflow)
      return unless workflow.trigger_kind == Workflows::BreakGlassRepair.trigger_kind
      return if workflow.problem_code == CODE && workflow.problem_evidence.to_h.key?("reverted")

      job = workflow.job.reload
      failures = begin
        Validator.new(job).violations
      rescue StandardError => error
        validator_error = error.class.name
        [ :validation_failed ]
      end
      failures |= Array(workflow.artifact("break_glass_violations")).map(&:to_sym)
      failures << :repair_failed unless workflow.succeeded? || failures.any?
      if failures.empty?
        ActiveRecord.after_all_transactions_commit do
          WorkEngine::Reconciler.request(source: "break_glass", job:)
        end
        return
      end

      errors = Revert.new(workflow).call
      intervention = RecoveryIntervention.find_by(resulting_workflow_id: workflow.id, action: "break_glass")
      job.reload
      job.pause_manually!(by_user: User.find_by(id: intervention&.actor_id))
      job.set_needs_attention!(reason: CODE)
      evidence = { violations: failures, reverted: errors.empty?, inverse_errors: errors }
      evidence[:validator_error] = validator_error if validator_error
      workflow.declare_problem(Problem[CODE, evidence:])
      workflow.update_columns(workflow.slice(:problem_code, :problem_evidence, :problem_provenance))
      run = workflow.runs.reorder(:id).last
      JobLog.append!(run:, chunk: "[break-glass] #{CODE} #{evidence.to_json}") if run
    end
  end
end
