module Achievements
  # One adapter per domain event the evaluators understand. An adapter turns an
  # event payload into the three things evaluation needs -- did the thing
  # complete, who may be credited, and what is it about -- so evaluators stay
  # event-agnostic and adding an event is adding a class.
  module EventAdapters
    class Base
      # Subclasses decide which work is creditable to a person: only work an
      # operator started themselves. Scheduled fires, ingested issues, coworker
      # or insight work and infrastructure belong to the installation, not to
      # whichever account happens to own the record.
      def self.credits_user?(user_id) = user_id.present? && ::User.exists?(id: user_id)

      def initialize(event) = @event = event

      attr_reader :event

      def completed? = raise(NotImplementedError)
      def attributed_user_id = raise(NotImplementedError)
      def subject = raise(NotImplementedError)
      def evidence = raise(NotImplementedError)
    end

    class JobClosed < Base
      LANDED_REASONS = %w[pr_merged].freeze
      CREDITED_KINDS = %w[direct].freeze
      CREDITED_ORIGIN = "core".freeze

      def completed? = event[:job_id].present? && ::Job::SUCCESSFUL_CLOSURE_REASONS.include?(event[:closure_reason].to_s)

      # Only an operator's own direct prompt, created by core rather than a
      # plugin or scheduler, credits its creator. Closing, merging, or
      # reviewing someone else's Job never does.
      def attributed_user_id
        return nil unless CREDITED_KINDS.include?(event[:kind].to_s) && event[:origin].to_s == CREDITED_ORIGIN

        self.class.credits_user?(event[:user_id]) ? event[:user_id] : nil
      end

      def subject = Subject.new(kind: :job, id: event[:job_id])

      def evidence
        { "event" => event.name, "closure_reason" => event[:closure_reason].to_s, "kind" => event[:kind].to_s }
      end
    end

    class EpicUpserted < Base
      DONE_STATE = "done".freeze
      CREDITED_ORIGIN = "operator".freeze

      def completed? = event[:epic_id].present? && event[:state].to_s == DONE_STATE

      def attributed_user_id
        return nil unless event[:origin].to_s == CREDITED_ORIGIN

        self.class.credits_user?(event[:user_id]) ? event[:user_id] : nil
      end

      def subject = Subject.new(kind: :epic, id: event[:epic_id])

      def evidence = { "event" => event.name, "state" => event[:state].to_s }
    end

    class JobCreated < Base
      def completed? = event[:job_id].present?
      def attributed_user_id = self.class.credits_user?(event[:user_id]) ? event[:user_id] : nil
      def subject = Subject.new(kind: :job, id: event[:job_id])
      def evidence = { "event" => event.name, "kind" => event[:kind].to_s }
    end

    class EpicCreated < Base
      def completed? = event[:epic_id].present?
      def attributed_user_id = event[:origin].to_s == "operator" && self.class.credits_user?(event[:user_id]) ? event[:user_id] : nil
      def subject = Subject.new(kind: :epic, id: event[:epic_id])
      def evidence = { "event" => event.name, "origin" => event[:origin].to_s }
    end

    class Action < Base
      def completed? = event[:user_id].present?
      def attributed_user_id = self.class.credits_user?(event[:user_id]) ? event[:user_id] : nil
      def subject
        kind = event[:epic_id].present? ? :epic : :job
        Subject.new(kind:, id: event[:epic_id] || event[:job_id])
      end
      def evidence = { "event" => event.name }
    end

    class ApprovalAction < Action
      def completed? = event[:approved_by_user_id].present?
      def attributed_user_id
        self.class.credits_user?(event[:approved_by_user_id]) ? event[:approved_by_user_id] : nil
      end
    end

    class PluginEnabled < Base
      def completed? = event[:external] == true
      def attributed_user_id = nil
      def subject = Subject.new(kind: :installation, id: 1)
      def evidence = { "event" => event.name }
    end

    class ScheduledTaskCreated < Base
      def completed? = event[:recurring] == true && event[:system] != true
      def attributed_user_id = self.class.credits_user?(event[:user_id]) ? event[:user_id] : nil
      def subject = Subject.new(kind: :installation, id: 1)
      def evidence = { "event" => event.name }
    end

    REGISTRY = {
      "job.created" => JobCreated, "job.closed" => JobClosed,
      "job.approved" => ApprovalAction, "job.feedback_created" => Action,
      "job.retry_requested" => Action, "job.reopened" => Action,
      "epic.created" => EpicCreated, "epic.upserted" => EpicUpserted,
      "plugin.enabled" => PluginEnabled, "scheduled_task.created" => ScheduledTaskCreated
    }.freeze

    def self.for(event) = REGISTRY[event.name]&.new(event)
    def self.event_names = REGISTRY.keys
  end
end
