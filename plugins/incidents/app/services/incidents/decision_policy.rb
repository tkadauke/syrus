module Incidents
  class DecisionPolicy
    attr_reader :incident, :proposal

    def initialize(incident, proposal)
      @incident = incident
      @proposal = proposal
    end

    def self.for(action)
      { "file" => Filing, "resolve" => Resolution, "reopen" => Reopening,
        "sign_off" => Review, "expand_audience" => Expansion }.fetch(action) { raise Decisions::Invalid }
    end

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
    def lock_access!(user)
      ids = access_repository_ids
      Syrus::Host::RepositoryRecord.where(id: ids).order(:id).lock.pluck(:id)
      Syrus::Host::RepositoryMembershipRecord.where(repository_id: ids).order(:id).lock.pluck(:id)
      teams = Syrus::Host::TeamRepositoryRecord.where(repository_id: ids).order(:id).lock.pluck(:team_id)
      # Repository grants serialize on the repository above. Membership
      # inserts for each granted team serialize on the team itself.
      Syrus::Host::TeamRecord.where(id: teams).lock.order(:id).pluck(:id)
      Syrus::Host::TeamMembershipRecord.where(team_id: teams).order(:id).lock.pluck(:id)
      user.reload(lock: true)
    end

    def access_repository_ids = repository_ids

    def authorize!(user)
      raise Decisions::Forbidden unless eligible?(user) && Responder.where(incident: incident, user_id: user.id).lock.first
    end

    def validate!
      raise Decisions::Invalid unless incident && valid_states.include?(incident.decision_state)
      raise Decisions::Invalid unless proposal.keys.sort == fields.sort &&
        proposal.values.all? { |value| value.is_a?(String) && value.present? }
    end

    def audience(ids = repository_ids)
      direct = Syrus::Host::RepositoryMembershipRecord.where(repository_id: ids).pluck(:user_id)
      teams = Syrus::Host::TeamRepositoryRecord.where(repository_id: ids).select(:team_id)
      [ ids, (direct | Syrus::Host::TeamMembershipRecord.where(team_id: teams).pluck(:user_id)).sort ]
    end

    def replacements(scope) = scope
    def audience_preview(_snapshot) = nil
    def workflow_scope?(repository_id) = repository_ids.include?(repository_id)
    def requires_incident? = true

    def snapshot
      [ incident.attributes.except("created_at", "updated_at").sort,
        incident.updated_at.utc.iso8601(6), incident.decision_state, audience ]
    end

    # The accepted event itself records the transition and exact signed contents.
    def apply!(user)
      incident.touch
      incident
    end

    class Resolution < DecisionPolicy
      def valid_states = %w[active]
      def fields = %w[verification risks impact_ended_at]
      def resulting_state = "resolved"

      def validate!
        super
        raise Decisions::Invalid if Time.iso8601(proposal.fetch("impact_ended_at")) > Time.current
      rescue ArgumentError
        raise Decisions::Invalid
      end
    end

    class Reopening < DecisionPolicy
      def valid_states = %w[resolved reviewed]
      def fields = %w[impact]
      def resulting_state = "active"

      def apply!(user)
        incident.update!(impact: proposal.fetch("impact"))
        incident
      end
    end

    class Review < DecisionPolicy
      def valid_states = %w[resolved]
      def fields = %w[review_revision review follow_up]
      def resulting_state = "reviewed"

      # A new report of impact invalidates an open review even before a
      # responder accepts it. Withdrawal cannot revive the old signature.
      def snapshot
        [ super, DecisionRequest.where(incident_id: incident.id, action: "reopen").maximum(:id) ]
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

      def audience_preview(snapshot)
        current, expanded, slug = snapshot
        _, readers = current.last
        { "repository" => slug, "before" => readers.size, "after" => expanded.last.size }
      end

      def snapshot
        current = super
        ids, readers = current.last
        expanded = [ ids | [ target_id ], (readers | audience([ target_id ]).last).sort ]
        [ current, expanded, target.slug ]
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

    class Filing < DecisionPolicy
      def repository_ids = proposal.fetch("repository_ids")
      def requires_incident? = false
      def workflow_scope?(repository_id) = repository_ids == [ repository_id ]

      def audience_preview(snapshot)
        { "repositories" => snapshot.last.map { |owner, name| "#{owner}/#{name}" } }
      end

      def snapshot = [ audience, repositories.order(:id).pluck(:owner, :name) ]
      def resulting_state = "active"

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
        raise Decisions::Invalid unless (proposal.keys - %w[title impact objective level repository_ids]).empty? &&
          proposal.except("repository_ids").values.all? { |value| value.is_a?(String) }
      end

      def validate!
        validate_shape!
        raise Decisions::Invalid unless build.valid?
      end

      def apply!(user)
        record = build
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
        Incident.new(proposal.except("repository_ids").merge(incident_repositories: links))
      end
    end
  end
end
