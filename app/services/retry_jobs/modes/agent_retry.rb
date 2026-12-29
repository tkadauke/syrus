module RetryJobs
  module Modes
    class AgentRetry < Mode
      def initialize(choice: nil, actor: nil, **arguments)
        super(**arguments)
        @actor = actor
        @choice = choice
      end

      def preflight
        @selection = selection
        return failure(I18n.t("repairs.choice_stale")) unless @selection

        success(@selection.presentation.merge("source_workflow_id" => @selection.source.step.workflow_id,
          "failed_step_id" => @selection.source.step_id))
      end

      # Keep the preflight metadata stable across an external call. The
      # executor independently rebuilds the choice under the workflow lock.
      def recovery_action = @selection&.operation
      def probe? = recovery_action == "recheck_external"

      def enqueue_probe(actor:, origin:)
        @selection ||= selection
        return unless probe?

        probe, created = Job.transaction do
          source = @selection.locked_probe_source
          next unless source

          workflow = source.step.workflow
          next unless JobPolicy.new(actor, workflow.job).manage_execution?

          # A worker may disappear without reporting completion. Allow
          # replacement after the invocation timeout plus dispatch grace.
          if (id = source.artifacts.to_h["retry_probe_id"])
            current = ProviderProbe.lock.find_by(id:, user_id: source.user_id, provider: @selection.provider)
            if current && !current.completed? && current.details["retry_choice"] == @choice &&
                (current.started_at || current.created_at) > (ProviderProbes::Request::TIMEOUT + 1.minute).ago
              next [ current, false ]
            end
          end

          registered = ProviderProbe.create!(user: source.user, provider: @selection.provider,
            worker_os: workflow.planned_execution_requirement.capabilities.fetch("os").first,
            state: "queued", details: { "retry_choice" => @choice, "source_run_id" => source.id })
          source.update!(artifacts: source.artifacts.to_h.merge("retry_probe_id" => registered.id))
          [ registered, true ]
        end
        return probe unless created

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
        workflow = source_workflow
        return unless workflow && @choice.present?

        Repairs::Availability.new(job, workflow:).offered_choices
          .find { |option| option.identity == @choice }
      end
    end
  end
end
