module WorkflowOutcomeOverrides
  module Resumers
    class OptionalReview
      def self.call(override)
        result = RetryFailedStepEnqueuer.call(workflow: override.workflow, skip_override: override)
        raise Resumer::ResumeFailed, result.error unless result.success?

        result
      end
    end
  end
end
