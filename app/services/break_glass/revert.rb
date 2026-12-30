module BreakGlass
  class Revert
    # A terminal transition may restore a cancelled sibling. That sibling
    # has disappeared from Lineage's active set, so include the journal's
    # rows before taking any descendant locks, even for a Run-led cascade.
    def self.include_targets!(siblings, ids)
      repairs = siblings.select { |workflow| workflow.trigger_kind == Workflows::BreakGlassRepair.trigger_kind }
      return if repairs.empty?

      runs = Run.where(step_id: Step.where(workflow_id: repairs.map(&:id)).select(:id))
      targets = BreakGlassEffect.where(run_id: runs.select(:id), subject_type: %w[Workflow WorkUnit Step Run])
        .distinct.pluck(:subject_type, :subject_id).group_by(&:first)
      return if targets.empty?

      [ Workflow, WorkUnit, Step, Run ].each { |model| ids[model].concat(targets.fetch(model.name, []).map(&:last)) }
      units = WorkUnit.where(workflow_id: ids[Workflow]).or(WorkUnit.where(id: ids[WorkUnit]))
      units.pluck(:id, :work_intent_id).each do |unit_id, intent_id|
        ids[WorkUnit] << unit_id
        ids[WorkIntent] << intent_id
      end
      workflows = siblings.map(&:id) | ids[Workflow]
      ids[Step].concat(Step.where(workflow_id: workflows).pluck(:id))
      ids[Run].concat(Run.where(step_id: ids[Step]).pluck(:id))
    end

    def initialize(workflow)
      @workflow = workflow
      @github = GithubInverse.new(workflow.job.repository)
    end

    def call
      effects = BreakGlassEffect.where(run_id: @workflow.runs.select(:id)).reorder(id: :desc).preload(:subject)
      effects.filter_map do |effect|
        if effect.inverse.key?("restore_refs") || effect.tool == "github"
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
      subject = effect.subject || raise(ActiveRecord::RecordNotFound)
      values = effect.inverse.dup
      if values.key?("cancellation")
        restore_columns(subject.job, { state: values.delete("parent_state") }) if values.key?("parent_state")
        # Attribution is first-write-wins. Remove only a new event.
        subject.workflow_artifact_values.where(key: "cancellation").delete_all unless values.delete("cancellation")
        owner = values.delete("owner")
        intent = values.delete("intent")
        locks = values.delete("owner_locks")
        if owner
          unit = WorkUnit.find_by!(id: owner.fetch("id"), workflow_id: subject.id)
          restore_rows(unit.work_unit_locks, locks)
          restore_rows(WorkIntent.where(id: unit.work_intent_id), [ intent ]) if intent
          restore_columns(unit, owner.except("id"))
        end
        restore_rows(subject.steps, values.delete("steps"))
        restore_rows(subject.runs, values.delete("runs"))
        questions = AgentQuestion.where(run_id: subject.runs.select(:id))
        restore_rows(questions, values.delete("questions"))
      end
      if values.key?("locks")
        restore_rows(subject.work_unit_locks, values.delete("locks"))
        intent = values.delete("intent")
        restore_rows(WorkIntent.where(id: subject.work_intent_id), [ intent ]) if intent
      end
      values.delete("queue_job_id")
      restore_columns(subject, values) unless values.empty?
    end

    def restore_columns(record, attributes)
      # A cancellation may also touch a preloaded subject. Increment the
      # persisted revision so both paths share the same ordering.
      model = record.class
      if record.has_attribute?(:entity_revision)
        attributes = attributes.merge("entity_revision" => model.arel_table[:entity_revision] + 1)
      end
      raise ActiveRecord::RecordNotFound unless model.where(id: record.id).update_all(attributes) == 1
    end

    def restore_rows(scope, rows)
      records = scope.where(id: rows.pluck("id")).index_by(&:id)
      rows.each { |row| restore_columns(records.fetch(row.fetch("id")), row.except("id")) }
    end
  end
end
