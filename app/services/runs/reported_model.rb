module Runs
  # A provider CLI started without a pinned model runs the account's own
  # default, so Syrus learns which model ran only from what the CLI reports.
  # Record it where nothing chose one in advance: on the Run, and on the Run's
  # review evidence, whose model is otherwise frozen at capture. Both writes
  # are write-once -- a model already recorded is never replaced.
  module ReportedModel
    module_function

    def record!(run, model)
      model = model.to_s.strip.presence
      return if run.nil? || model.nil?

      now = Time.current
      if ::Run.where(id: run.id).where(model: [ nil, "" ]).update_all(model: model, updated_at: now).positive?
        run.model = model
        run.clear_attribute_changes([ :model ])
      end
      ::ReviewEvidence.where(run_id: run.id).where(model: [ nil, "" ]).update_all(model: model, updated_at: now)
    end
  end
end
