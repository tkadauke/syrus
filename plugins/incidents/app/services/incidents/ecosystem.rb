module Incidents
  # Implementation and review prompts receive incident guidance through the
  # host's ecosystem capabilities; each answers nil/[] when it has nothing.
  class Ecosystem
    class << self
      def key = :incidents
      def display_name = "Incidents"

      def prompt_context(context)
        return unless context.job

        Guidance.new(context.job.user, context.repository || context.job.repository).implementation_context(context.job)
      end

      def review_criteria(context)
        return [] unless context.job && context.changed_files.present?

        Guidance.new(context.job.user, context.repository || context.job.repository).review_criteria(context.changed_files)
      end
    end
  end
end
