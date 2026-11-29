module PendingActions
  class ReconcileCoworkerEnvironment < CoworkerEnvironmentAction
    action_key "reconcile_coworker_environment"
    def perform
      Coworkers::EnvironmentReconciler.new.call(environment:)
      environment.reload
    end
    private
    def revision_required? = false
  end
end
