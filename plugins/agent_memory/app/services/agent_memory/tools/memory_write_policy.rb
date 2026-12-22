module AgentMemory
  module Tools
    class MemoryWritePolicy
      REGISTRY = {
        "agent_rebase" => "AgentMemory::Tools::MemoryWritePolicy::RebaseConflict",
        "stack_agent_rebase" => "AgentMemory::Tools::MemoryWritePolicy::RebaseConflict"
      }.freeze

      def self.for(context)
        policy_class_name = REGISTRY.fetch(context.run&.step&.kind, Default.name)
        policy_class_name.constantize.new(context)
      end

      def initialize(context)
        @context = context
      end

      def rejection_for(_content) = nil

      class Default < MemoryWritePolicy
      end

      class RebaseConflict < MemoryWritePolicy
        def rejection_for(_content)
          return nil unless retry_storm?

          "write_memory rejected: memory writes from a rebase run are paused during an active " \
            "rebase retry storm. Leave conflict findings in the run summary instead."
        end

        private

        attr_reader :context

        def retry_storm?
          prior_failures = Syrus::Host::RebaseAttemptGuard.consecutive_failures(context.job)
          prior_failures >= Syrus::Host::RebaseAttemptGuard::MEMORY_WRITE_RETRY_STORM_THRESHOLD
        end
      end
    end
  end
end
