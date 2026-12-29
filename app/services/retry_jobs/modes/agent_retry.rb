module RetryJobs
  module Modes
    class AgentRetry < Mode
      def initialize(choice: nil, actor: nil, **arguments)
        super(**arguments)
        @actor = actor
        @choice = choice
      end

      def preflight
        return failure(I18n.t("repairs.choice_stale")) unless selection

        success(selection.presentation.merge("source_workflow_id" => source_workflow.id,
          "failed_step_id" => selection.source.step_id))
      end

      def recovery_action = selection.operation
      def probe? = selection.operation == "recheck_external"

      def enqueue_probe(actor:, origin:)
        source = selection.source
        probe = ProviderProbe.create!(user: source.user, provider: selection.provider,
          worker_os: source_workflow.planned_execution_requirement.capabilities.fetch("os").first,
          state: "queued", details: { "retry_choice" => @choice, "source_run_id" => source.id })
        source.with_lock do
          source.update!(artifacts: source.artifacts.to_h.merge("retry_probe_id" => probe.id))
        end
        queue = WorkerCapabilities.queue_names_for("runs", capabilities: { "os" => [ probe.worker_os ] }).last
        RecheckAgentJob.set(queue:).perform_later(probe.id, actor.id, origin)
        probe
      end

      def execute(plan: nil, probe: nil)
        workflow = source_workflow
        unless workflow && @choice.present?
          return RetryFailedStepEnqueuer::Result.new(run: nil, workflow:, step: nil, error: I18n.t("repairs.choice_stale"))
        end

        RetryFailedStepEnqueuer.call(workflow:, choice: @choice, probe:, operator: @actor)
      end

      private

      def selection
        return unless source_workflow && @choice.present?

        @selection ||= Repairs::Availability.new(job, workflow: source_workflow).offered_choices
          .find { |option| option.identity == @choice }
      end
    end
  end
end
