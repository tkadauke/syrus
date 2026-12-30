module BreakGlass
  class Revert
    def initialize(workflow)
      @workflow = workflow
      @github = GithubInverse.new(workflow.job.repository)
    end

    def call
      effects = BreakGlassEffect.where(run_id: @workflow.runs.select(:id)).order(id: :desc)
      effects.filter_map do |effect|
        if effect.tool == "github"
          @github.call(effect.inverse)
        else
          ApplicationRecord.transaction(requires_new: true) { restore(effect) }
        end
        nil
      rescue StandardError => error
        { effect_id: effect.id, error: error.class.name }
      end
    end

    private

    # Inverses are projections produced by StateTools. Restore only those
    # columns, without firing new AASM events or scheduling replacement work.
    def restore(effect)
      subject = effect.subject
      values = effect.inverse.dup
      Array(values.delete("locks")).each do |row|
        subject.work_unit_locks.find(row.fetch("id")).update_columns(row.except("id"))
      end
      Array(values.delete("steps")).each { |id, state| subject.steps.find(id).update_columns(state:) }
      Array(values.delete("runs")).each { |id, state| subject.runs.find(id).update_columns(state:) }
      values.delete("queue_job_id")
      subject.update_columns(values) unless values.empty?
    end
  end
end
