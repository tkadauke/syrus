module Incidents
  class DecisionPolicy
    attr_reader :incident, :proposal

    def initialize(incident, proposal)
      @incident = incident
      @proposal = proposal
    end

    def self.for(action)
      { "update" => Update, "mitigate" => Mitigation, "reactivate" => Reactivation,
        "activate" => Activation, "complete" => Completion, "file" => Filing, "attach_evidence" => Attachment, "resolve" => Resolution, "reopen" => Reopening,
        "draft_review" => ReviewDraft, "sign_off" => Review, "merge" => Merge, "expand_audience" => Expansion }.fetch(action) { raise Decisions::Invalid }
    end

    def self.response_proposal(proposal, _scope) = proposal

    def repository_ids
      incident.incident_repositories.order(:repository_id).pluck(:repository_id)
    end

    def visible?(user)
      incident && Policy.new(user).scope.exists?(id: incident.id)
    end

    def eligible?(user)
      visible?(user) && Responder.exists?(incident: incident, user_id: user.id)
    end

    # Hold the grants used by accessible_to and writable_by through the audit
    # insert. A role downgrade need not change the set of readers.
    def lock_access!(user, additional_ids: [])
      DecisionPolicy.lock_grants!(access_repository_ids | additional_ids)
      user.reload(lock: true)
    end

    def self.lock_grants!(ids)
      Syrus::Host::RepositoryRecord.where(id: ids).order(:id).lock.pluck(:id)
      Syrus::Host::RepositoryMembershipRecord.where(repository_id: ids).order(:id).lock.pluck(:id)
      teams = Syrus::Host::TeamRepositoryRecord.where(repository_id: ids).order(:id).lock.pluck(:team_id)
      # Repository grants serialize on the repository above. Membership
      # inserts for each granted team serialize on the team itself.
      Syrus::Host::TeamRecord.where(id: teams).lock.order(:id).pluck(:id)
      Syrus::Host::TeamMembershipRecord.where(team_id: teams).order(:id).lock.pluck(:id)
    end

    def self.reader_grants(ids)
      direct = Syrus::Host::RepositoryMembershipRecord.where(repository_id: ids).pluck(:user_id, :repository_id)
      teams = Syrus::Host::TeamRepositoryRecord.where(repository_id: ids).pluck(:team_id, :repository_id).group_by(&:first)
      inherited = Syrus::Host::TeamMembershipRecord.where(team_id: teams.keys).pluck(:user_id, :team_id).flat_map do |user_id, team_id|
        teams.fetch(team_id).map { |_, repo_id| [ user_id, repo_id ] }
      end
      (direct | inherited).group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
    end

    def access_repository_ids = repository_ids

    def authorize!(user)
      raise Decisions::Forbidden unless eligible?(user) && Responder.where(incident: incident, user_id: user.id).lock.first
    end

    def validate!
      raise Decisions::Invalid unless incident && valid_states.include?(incident.decision_state)
      raise Decisions::Invalid unless proposal.keys.sort == fields.sort &&
        proposal.values.all? { |value| value.is_a?(String) && value.present? && value.bytesize <= 60_000 }
    end

    def audience(ids = repository_ids)
      direct = Syrus::Host::RepositoryMembershipRecord.where(repository_id: ids).pluck(:user_id)
      teams = Syrus::Host::TeamRepositoryRecord.where(repository_id: ids).select(:team_id)
      [ ids, (direct | Syrus::Host::TeamMembershipRecord.where(team_id: teams).pluck(:user_id)).sort ]
    end

    def replacements(scope) = scope
    def audience_preview(_snapshot) = nil
    def workflow_scope?(repository_id) = repository_ids.include?(repository_id)
    def restricted_follow_up?(_user) = false
    def requires_incident? = true
    def direct? = false
    def record_immediately?(_actor_kind) = direct?
    def proposable? = true
    def revision_write? = direct?
    def superseded_by_recording = DecisionRequest.all

    def snapshot
      [ incident.attributes.except("created_at", "updated_at", "merged_into_id").sort,
        incident.updated_at.utc.iso8601(6), incident.decision_state, ResponseHistory.latest_id(incident), audience ]
    end

    # The accepted event itself records the transition and exact signed contents.
    def apply!(user)
      incident.touch
      incident
    end

    def response_revision(version = snapshot)
      Digest::SHA256.hexdigest(JSON.generate(version))
    end

    def timestamp(field)
      Time.zone.rfc3339(proposal.fetch(field))
    rescue ArgumentError
      raise Decisions::Invalid
    end

    class Direct < DecisionPolicy
      def direct? = true
      def proposable? = false
      def valid_states = %w[active]
    end

    class Update < Direct
      FIELDS = %w[summary hypotheses next_action next_update].freeze
      def valid_states = %w[scheduled active mitigated]
      def fields = FIELDS + (incident.planned? ? [] : %w[level impact])
      def audience_preview(_snapshot) = { "previous_level" => incident.level }

      def validate!
        raise Decisions::Invalid unless valid_states.include?(incident.decision_state) &&
          (proposal.keys - fields).empty? && proposal.values.all? { |v| v.is_a?(String) && v.bytesize <= 16_000 }
        raise Decisions::Invalid if proposal.key?("level") && !%w[L1 L2 L3].include?(proposal["level"])
        raise Decisions::Invalid if proposal.key?("impact") && proposal["impact"].blank?
        timestamp("next_update") unless proposal["next_update"].to_s.empty?
      end

      def apply!(user)
        incident.assign_attributes(proposal.slice("impact", "level"))
        incident.changed? ? incident.save! : incident.touch
        nil
      end
    end

    class Intervention < Direct
      def fields = %w[intervention impact]
      def resulting_state = "mitigated"

      def validate!
        super
        raise Decisions::Invalid if incident.planned?
      end

      def apply!(user)
        incident.update!(impact: proposal.fetch("impact"))
        incident
      end
    end

    class Mitigation < Intervention
      def record_immediately?(actor_kind) = actor_kind != "api_token"
      def fields = super + proposal.keys.intersection(%w[mitigated_at])

      def validate!
        super
        return unless proposal.key?("mitigated_at")

        time = timestamp("mitigated_at")
        lower = ResponseHistory.lower_bound(incident)
        raise Decisions::Invalid if time.future? || (lower && time < lower)
      end
    end

    class Reactivation < Intervention
      def valid_states = %w[mitigated]
      def resulting_state = "active"
    end

    class Activation < Direct
      def valid_states = %w[scheduled]
      def fields = []
      def resulting_state = "active"

      def validate!
        super
        raise Decisions::Invalid unless incident.planned?
      end
    end

    class Completion < DecisionPolicy
      def valid_states = %w[active]
      def fields = %w[outcome verification]
      def resulting_state = "completed"

      def validate!
        super
        raise Decisions::Invalid unless incident.planned?
      end
    end

    class Resolution < DecisionPolicy
      def valid_states = %w[active mitigated]
      def fields = %w[verification risks impact_ended_at]
      def resulting_state = "resolved"

      def validate!
        super
        raise Decisions::Invalid if incident.planned?
        finish = timestamp("impact_ended_at")
        lower = ResponseHistory.lower_bound(incident)
        raise Decisions::Invalid if finish.future? || (lower && finish < lower)
      end
    end

    class Reopening < DecisionPolicy
      def valid_states = %w[resolved reviewed]
      def fields = %w[impact] + proposal.keys.intersection(%w[started_at detected_at])
      def resulting_state = "active"

      def validate!
        super
        raise Decisions::Invalid if incident.planned?
        lower = ResponseHistory.lower_bound(incident)
        proposal.keys.intersection(%w[started_at detected_at]).each do |field|
          time = timestamp(field)
          raise Decisions::Invalid if time.future? || (lower && time < lower)
        end
      end

      def apply!(user)
        incident.update!(impact: proposal.fetch("impact"))
        incident
      end
    end

    class Review < DecisionPolicy
      ANALYSIS = %w[scope duration detection timeline causal_factors contributing_factors uncertainty
                    recovery_evidence response_analysis safeguards].freeze
      PREVENTION = %w[components paths failure_conditions warning_signs safeguards regression_tests].freeze
      CONTENT = (%w[lesson investigation] | ANALYSIS | PREVENTION).freeze

      def resulting_state = incident.planned? ? "completed" : "reviewed"
      def proposable? = false
      def revision_write? = true
      def valid_state? = incident.decision_state == (incident.planned? ? "completed" : "resolved")

      def self.drafts(incident)
        DecisionRequest.where(incident: incident, action: "draft_review")
      end

      # A recurrence starts with a blank review, even if the prior draft was unsigned.
      def self.current_drafts(records)
        later_reopening = DecisionEvent.where(reopening: { outcome: "accepted", decision_request_id: DecisionRequest.where(action: "reopen").select(:id) })
          .from("incident_decision_events AS reopening").select("1")
          .where("reopening.result_incident_id = incident_decision_requests.incident_id AND reopening.id > incident_decision_events.id")
        latest = drafts(records).joins(:decision).where(later_reopening.arel.exists.not)
          .group(:incident_id).select("MAX(incident_decision_requests.id)")
        DecisionRequest.where(id: latest)
      end

      def current = self.class.current_drafts([ incident ]).first

      def required(peak_level: ResponseHistory.new(incident).payload[:peak_level])
        return %w[lesson] unless %w[L1 L2].include?(peak_level)

        %w[lesson] + ANALYSIS + (proposal["uncertainty"] == "unknown" ? %w[investigation] : [])
      end

      def validate!
        raise Decisions::Invalid unless valid_state?
        raise Decisions::Conflict if DecisionRequest.pending.exists?(incident: incident, action: "reopen")

        draft = current
        raise Decisions::Conflict unless draft && proposal["review_revision"] == draft.id.to_s &&
          proposal.slice(*CONTENT) == draft.proposal
        raise Decisions::Invalid unless required.all? { |key| proposal[key].present? }
        validate_follow_up! unless incident.planned?
      end

      def restricted_follow_up?(user)
        Reviews::Visibility.new([ proposal ], user).restricted?(proposal)
      end

      def validate_follow_up!
        item = FollowUp.where(incident: incident).find_by(id: proposal["follow_up_id"])
        raise Decisions::Conflict unless item && item.owner_user_id.present? &&
          Reviews.decision_fields(item).all? { |key, value| proposal[key] == value }

        link = item.work_link
        raise Decisions::Conflict if link&.removed_at
        return if FollowUp::DECISIONS.include?(item.disposition) && item.rationale.present?

        raise Decisions::Invalid unless link && item.due_on && !item.disposition
        job = Syrus::Host::JobRecord.where(id: link.target_ref).lock.first
        raise Decisions::Conflict unless job && %w[pending merged].include?(FollowUp.outcome(state: job.state, closure_reason: job.closure_reason))
      end

      # A new report of impact invalidates an open review even before a
      # responder accepts it. Withdrawal cannot revive the old signature.
      def snapshot
        events = TimelineEntry.where(incident: incident, event: true)
        edits = TimelineChange.where(timeline_entry_id: events.select(:id))
        [ super, self.class.drafts(incident).maximum(:id), DecisionRequest.where(incident: incident, action: "reopen").maximum(:id),
          events.maximum(:id), edits.maximum(:id) ]
      end
    end

    class ReviewDraft < Review
      def direct? = true
      def superseded_by_recording = DecisionRequest.where(action: "sign_off")
      def apply!(_user) = nil

      def validate!
        raise Decisions::Invalid unless valid_state? && proposal.present? && (proposal.keys - CONTENT).empty? &&
          proposal.values.all? { |value| value.is_a?(String) && value.bytesize <= 16_000 } &&
          proposal.values.any?(&:present?)
        raise Decisions::Invalid if proposal.key?("uncertainty") && !%w[known unknown].include?(proposal["uncertainty"])
      end
    end

    class Expansion < DecisionPolicy
      def target_id = proposal["repository_id"]

      def replacements(scope)
        scope.where("json_extract(incident_decision_requests.proposal, '$.repository_id') = ?", target_id)
      end

      def visible?(user)
        super && target_id.is_a?(Integer) && Policy.new(user).repositories.exists?(id: target_id)
      end

      def eligible?(user)
        super && Syrus::Host::RepositoryRecord.writable_by(user).exists?(id: target_id)
      end

      def validate!
        raise Decisions::Invalid unless proposal.keys == [ "repository_id" ] && !repository_ids.include?(target_id)
      end

      def workflow_scope?(repository_id) = false

      def access_repository_ids = repository_ids | [ target_id ]

      def preview_revision(snapshot) = Digest::SHA256.hexdigest(JSON.generate(snapshot))

      def audience_preview(snapshot)
        current, expanded, slug = snapshot
        _, readers = current.last
        { "repository" => slug, "before" => readers.size, "after" => expanded.last.size,
          "new_readers" => (expanded.last - readers).size }
      end

      def snapshot
        current = super
        ids, readers = current.last
        added = audience([ target_id ]).last
        expanded = [ ids | [ target_id ], (readers | added).sort ]
        [ current, expanded, target.slug, added ]
      end

      def apply!(user)
        IncidentRepository.create!(incident: incident, repository: target)
        incident.touch
        # Audience changes do not replace the last lifecycle transition.
        nil
      end

      private

      def target = Syrus::Host::RepositoryRecord.find(target_id)
    end

    class Attachment < DecisionPolicy
      # Only EvidenceAttachment can record the reviewed excerpt and target together.
      def proposable? = false

      def eligible?(user)
        visible?(user) && Policy.new(user).repositories_for(incident)
          .where(id: Syrus::Host::RepositoryRecord.writable_by(user).select(:id)).exists?
      end

      def authorize!(user)
        raise Decisions::Forbidden unless eligible?(user)
      end
    end

    class Filing < DecisionPolicy
      DETAILS = %w[symptoms environment detected_at started_at impact_ended_at cause source_links
                   template window_start window_end abort_conditions rollback_plan success_criteria outcome].freeze
      PLAN = %w[template window_start window_end abort_conditions rollback_plan success_criteria].freeze

      def repository_ids = proposal.fetch("repository_ids")
      def requires_incident? = false
      def workflow_scope?(repository_id) = repository_ids == [ repository_id ]

      def audience_preview(snapshot)
        { "readers" => snapshot.first.last.size, "repositories" => snapshot.last.map { |owner, name| "#{owner}/#{name}" } }
      end

      def snapshot = [ audience, repositories.order(:id).pluck(:owner, :name) ]
      def resulting_state = proposal["level"] == "L4" ? "scheduled" : "active"

      def visible?(user)
        Policy.new(user).repositories.where(id: repository_ids).count == repository_ids.size &&
          Syrus::Host::RepositoryRecord.writable_by(user).where(id: repository_ids).count == repository_ids.size
      end

      def eligible?(user) = visible?(user)

      def authorize!(user)
        raise Decisions::Forbidden unless eligible?(user)
      end

      def validate_shape!
        ids = proposal["repository_ids"]
        raise Decisions::Invalid if incident || !ids.is_a?(Array) || ids.empty? || ids.uniq != ids ||
          !ids.all? { |id| id.is_a?(Integer) && id.positive? }
        raise Decisions::Invalid unless (proposal.keys - DETAILS - %w[title impact objective level repository_ids lead_user_id]).empty? &&
          proposal.except("repository_ids", "lead_user_id").values.all? { |value| value.is_a?(String) && value.bytesize <= 16_000 }
        raise Decisions::Invalid if proposal.key?("lead_user_id") && !proposal["lead_user_id"].is_a?(Integer)
      end

      def validate!
        validate_shape!
        record = build
        raise Decisions::Invalid unless record.valid?
        lead = proposal["lead_user_id"]
        raise Decisions::Invalid if lead && !audience.last.include?(lead)

        if record.planned?
          raise Decisions::Invalid unless %w[migration exercise].include?(proposal["template"]) &&
            PLAN.all? { |field| proposal[field].present? } && timestamp("window_start") < timestamp("window_end")
          raise Decisions::Invalid if proposal.slice("impact", "started_at", "impact_ended_at", "cause", "detected_at").values.any?(&:present?)
        else
          raise Decisions::Invalid if proposal.slice(*PLAN, "outcome", "objective").values.any?(&:present?)
          start, finish, detected = %w[started_at impact_ended_at detected_at].map do |key|
            timestamp(key) if proposal[key].present?
          end
          raise Decisions::Invalid if [ start, finish, detected ].compact.any?(&:future?) || (start && finish && start > finish)
        end
      end

      def apply!(user)
        record = build
        record.lead_user_id ||= user.id
        record.save!
        Responder.create!(incident: record, user_id: user.id)
        record
      end

      def repositories
        Syrus::Host::RepositoryRecord.where(id: repository_ids)
      end

      private

      def build
        links = repositories.map { |repo| IncidentRepository.new(repository: repo) }
        Incident.new(proposal.except("repository_ids", *DETAILS).merge(intake: proposal.slice(*DETAILS), incident_repositories: links))
      end
    end
  end
end
