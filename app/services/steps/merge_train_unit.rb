module Steps
  # Train failures belong to the train, including when recovery is reached
  # through one of its member Jobs.
  module MergeTrainUnit
    extend Base::RecoveryDeclarations
    recovery_family

    recovers :merge_train_rebuild_required, with: :rebuild_unit, automatic: false,
             session: :fresh, target: :self, guidance: :none,
             copy: {
               "headline" => "Rebuild %{merge_train}",
               "explanation" => "Rebuild the merge train and all of its member Jobs."
             }
    recovers :merge_train_rebase_conflict, with: :escalate, automatic: false,
             session: :fresh, target: :self, guidance: :required
    recovers :landing_validation_unproven, with: :restart_workflow, automatic: true,
             session: :fresh, target: :self, guidance: :none
    recovers :grader_failure, with: :repair_with, automatic: false,
             session: :fresh, target: :self, guidance: :required
  end
end
