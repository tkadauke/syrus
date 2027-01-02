require "syrus/host"

module Syrus
  module Host
    module VisualActions
      # Only return authorized, projected choices. The submission endpoints
      # repeat the capability, revision and state checks before enqueueing.
      def self.targets(context, capability:, query: "", discover: false)
        jobs = ::Job.visible_to(context.user).where(state: %w[implemented approved landing])
        jobs = jobs.effectively_owned_by(context.user) unless context.user.admin?
        target = [ context.focus, context.current ].compact.find { |item| item[:type] == "job" }
        jobs = jobs.where(id: target[:id]) if target
        if query.present?
          id = /\A(?:JOB-|#)?(\d+)\z/i.match(query.strip)&.[](1)
          return [] unless id
          jobs = jobs.where(id:)
        end
        jobs = jobs.where(state: %w[implemented approved]) if capability == :review
        if capability == :comparison
          sources = ::Workflow.where(trigger_kind: ::VisualDiffSubmission::VISUAL_REVIEW_SOURCE_TRIGGER_KINDS)
          evidence = ::WorkflowArtifactValue.where(key: "visual_review_iterations")
          jobs = jobs.where(id: sources.where(id: evidence.select(:workflow_id)).select(:job_id))
        end
        choices = []
        ::Actions::Review::Visual.each_choice(jobs.includes(:repository), context) do |subject|
          next if target && subject.revision != target[:revision]
          commands = subject.commands(capability == :review ? [ "run_visual_review" ] : ::Actions::Review::Visual::KEYS)
          next if commands.empty?

          item = { review: commands["run_visual_review"], comparison: commands["run_visual_diff"] }
          next unless item[capability]

          return [ item ] if discover
          choices << item.merge(choice: subject.choice)
          break if choices.size == context.limit
        end
        choices
      end
    end

    api(VisualActions, since: "0.1.16", summary: "Lists eligible Job choices for manual visual workflows.", members: %w[targets])
  end
end
