require "digest"

module Achievements
  module Evaluators
    class Production < Base
      private

      def event_key(adapter, id = adapter.subject.id)
        "#{adapter.event.name}:#{id}"
      end
    end

    class ExactJobNumber < Production
      def initialize(number) = @number = number
      private def earned?(_definition, adapter) = adapter.subject.id.to_i == @number
    end
    class Centuria < ExactJobNumber
      def initialize = super(100)
    end
    class Mille < ExactJobNumber
      def initialize = super(1_000)
    end
    class DecemMilia < ExactJobNumber
      def initialize = super(10_000)
    end

    class ResMagnae < Production
      private def earned?(_definition, adapter)
        Progress.observe!(key: "epics_created", owner_key: "instance", event_key: event_key(adapter), threshold: 100) == 100
      end
    end

    class OmnibusHoris < Production
      private def earned?(_definition, adapter)
        return false unless adapter.event[:closure_reason].to_s.in?(EventAdapters::JobClosed::LANDED_REASONS)
        hour = adapter.event.occurred_at.in_time_zone(Rails.configuration.x.server_time_zone.name).hour
        Progress.observe!(key: "landing_hours", owner_key: "instance", event_key: hour, threshold: 24) == 24
      end
    end

    class SineManu < Production
      private def earned?(_definition, adapter) = adapter.event[:kind].to_s == "cron"
    end

    class NullaPetitio < Production
      private def earned?(_definition, adapter)
        adapter.event[:pr_number].blank? && adapter.event[:external_pr_number].blank? &&
          adapter.event[:closure_reason].to_s.in?(::Job::SUCCESSFUL_CLOSURE_REASONS)
      end
    end

    class SociiAdmissi < Production
      private def earned?(_definition, _adapter) = true
    end

    class EpicWithChildren < Production
      def initialize(clean: false) = @clean = clean
      private def earned?(_definition, adapter)
        epic = ::Epic.find_by(id: adapter.subject.id)
        return false unless epic && epic.jobs.count >= 10
        !@clean || !::Workflow.where(job_id: epic.jobs.select(:id), state: "failed").exists?
      end
    end
    class SineMacula < EpicWithChildren
      def initialize = super(clean: true)
    end
    class Architectus < EpicWithChildren; end

    class Initium < Production
      private def earned?(_definition, adapter)
        adapter.event[:kind].to_s == "direct" && adapter.event[:origin].to_s == "core"
      end
    end

    class CorrelatedLanding < Production
      def call(definition, adapter)
        return unless adapter.completed?
        return unless definition.subject_kinds.include?(adapter.subject.kind)
        owner = correlated_owner(adapter)
        return unless owner
        user_id = owner.delete_prefix("user:").to_i
        Outcome.new(user_id:, subject: adapter.subject, evidence: adapter.evidence)
      end
    end
    class CaveatInventum < CorrelatedLanding
      private def correlated_owner(adapter)
        return if adapter.event[:workflow_id].blank?

        Progress.owner_for(key: "feedback_workflow", event_key: adapter.event[:workflow_id])
      end
    end
    class PostFataResurgo < CorrelatedLanding
      private def correlated_owner(adapter)
        workflow_id = adapter.event[:workflow_id]
        if workflow_id.present? && Progress.observed?(key: "retry_workflow", event_key: workflow_id)
          return Progress.owner_for(key: "retry_workflow", event_key: workflow_id)
        end

        Progress.owner_for(key: "reopened_job", event_key: adapter.subject.id)
      end
    end

    class Ianitor < Production
      def call(_definition, adapter)
        return unless adapter.completed?
        return unless adapter.subject.kind == :job
        owner = Progress.owner_for(key: "approval", event_key: adapter.subject.id)
        return unless owner
        count = Progress.observe!(key: "approved_landings", owner_key: owner, event_key: adapter.subject.id, threshold: 100)
        return unless count == 100
        Outcome.new(user_id: owner.delete_prefix("user:").to_i, subject: adapter.subject, evidence: adapter.evidence)
      end
    end

    class ImperiumAutomatum < Production
      def call(_definition, adapter)
        return unless adapter.completed?
        return unless adapter.subject.kind == :job
        task_id = adapter.event[:scheduled_task_id]
        return if task_id.blank?
        owner = Progress.owner_for(key: "recurring_task", event_key: task_id)
        return unless owner
        count = Progress.observe!(key: "recurring_successes", owner_key: owner, event_key: adapter.subject.id, threshold: 100)
        return unless count == 100
        Outcome.new(user_id: owner.delete_prefix("user:").to_i, subject: adapter.subject, evidence: adapter.evidence)
      end
    end
  end
end
