module Incidents
  # Implementation and review prompts receive incident guidance through the
  # host's ecosystem capabilities; each answers nil/[] when it has nothing.
  class Ecosystem
    class << self
      def key = :incidents
      def display_name = "Incidents"

      def prompt_context(context)
        return unless context.job

        guidance(context).implementation_context(context.job)
      end

      def review_criteria(context)
        return [] unless context.job && context.changed_files.present?

        guidance(context).review_criteria(context.changed_files)
      end

      private

      def guidance(context)
        Guidance.new(context.job.user, context.repository || context.job.repository,
          agent_actor: context.agent_actor, capability_scopes: context.capability_scopes)
      end
    end
  end
end
