require "syrus/host"

module Syrus
  module Host
    module VisualActions
      # Only return authorized, projected choices. The submission endpoints
      # repeat the capability, revision and state checks before enqueueing.
      def self.targets(context, query: "")
        jobs = ::Job.visible_to(context.user).where(state: %w[implemented approved landing])
        jobs = jobs.effectively_owned_by(context.user) unless context.user.admin?
        target = [ context.focus, context.current ].compact.find { |item| item[:type] == "job" }
        jobs = jobs.where(id: target[:id]) if target
        if query.present?
          id = /\A(?:JOB-|#)?(\d+)\z/i.match(query.strip)&.[](1)
          return [] unless id
          jobs = jobs.where(id:)
        end
        choices = []
        jobs.reorder(id: :desc).limit(context.limit).each do |job|
          break if context.cancelled?
          subject = ::Actions::Review::Visual.new(context.user, job)
          next if target && subject.revision != target[:revision]
          commands = subject.commands
          next if commands.empty?

          choices << { choice: subject.choice, review: commands["run_visual_review"], comparison: commands["run_visual_diff"] }
        end
        choices
      end
    end

    api(VisualActions, since: "0.1.16", summary: "Lists eligible Job choices for manual visual workflows.", members: %w[targets])
  end
end
