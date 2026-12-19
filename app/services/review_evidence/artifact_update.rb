module ReviewEvidence::ArtifactUpdate
  module_function

  # Review artifacts are read/modify/write values. Keep the row lock around
  # the complete mutation so concurrent verdicts, collectors, and dispatchers
  # cannot replace one another's updates with a stale array.
  def call!(workflow:, artifact_key:)
    ApplicationRecord.transaction do
      workflow.with_lock do
        workflow.workflow_artifact_values.reset
        entries = Array(workflow.artifact(artifact_key))
        result = yield entries
        workflow.set_artifact!(artifact_key, entries)
        result
      end
    end
  end
end
