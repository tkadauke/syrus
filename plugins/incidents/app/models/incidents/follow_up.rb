module Incidents
  class FollowUp < Syrus::Host::Record
    self.table_name = "incident_follow_ups"
    belongs_to :incident
    belongs_to :work_link, optional: true
    after_commit { SearchIndex.refresh(incident_id) }
    after_save do
      if saved_change_to_owner_user_id? && owner_user_id && !disposition
        Notice.create!(incident: incident, follow_up: self, actor_id: author.fetch("user_id"), topic: "assignment")
      end
    end

    DECISIONS = %w[accepted_risk no_action].freeze
    MERGES = %w[pr_merged external_pr_merged promotion_landed emergency_landed hotfix_sync_landed].freeze
    CANCELLATIONS = %w[cancelled operator_cancelled local_mode_cancelled].freeze

    def self.outcome(target)
      return "pending" unless target[:state] == "closed"
      return "merged" if MERGES.include?(target[:closure_reason])
      return "cancelled" if CANCELLATIONS.include?(target[:closure_reason])

      "decision_needed"
    end

    def project(status, today:)
      outstanding = !disposition && status != "merged"
      { id: id, link_id: work_link_id, owner_user_id: owner_user_id, due_on: due_on,
        status: disposition || status, rationale: SharedText.redact(rationale),
        outstanding: outstanding, overdue: outstanding && due_on.present? && due_on < today,
        decision_needed: outstanding && %w[cancelled decision_needed].include?(status) }
    end
  end
end
