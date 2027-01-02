module Incidents
  # Requests only address existing readers. Serialize replies with membership
  # changes so a late answer cannot consume a subsequent invitation.
  class Invitations < Participation
    def self.pending(user)
      events = ParticipationEvent.where(target: "user-#{user.id}", operation: %w[invite accept_invite decline_invite])
      answered = ParticipationEvent.where(user_id: user.id, coworker_id: nil, operation: %w[join leave])
      latest = events.or(answered).group(:incident_id).select("MAX(id)")
      events.where(id: latest, operation: "invite")
    end

    def options
      return {} if @incident.merged_into_id

      unless responding?
        row = self.class.pending(@user).find_by(incident: @incident)
        return row ? { invitation: { id: row.id, from: row.user_id } } : {}
      end

      { invitees: candidates.order(:name, :id).pluck(:id, :name) }
    end

    def submit(user_id: nil, request_id: nil, accept: nil)
      raise Decisions::Forbidden unless Decisions.human! == @user

      @incident.with_lock do
        @policy.lock_access!(@user)
        raise Decisions::Forbidden unless @scope.scope.exists?(id: @incident.id)
        raise Decisions::Conflict if @incident.merged_into_id

        if user_id
          raise Decisions::Forbidden unless responding? && user_id.is_a?(Integer)
          raise Decisions::Invalid if request_id || !accept.nil?

          reader = candidates.find(user_id)
          raise Decisions::Conflict if self.class.pending(reader).exists?(incident: @incident)

          record("invite", reader.id)
        else
          raise Decisions::Invalid unless request_id.is_a?(Integer) && [ true, false ].include?(accept)
          raise Decisions::Conflict if responding? || !self.class.pending(@user).exists?(incident: @incident, id: request_id)

          record(accept ? "accept_invite" : "decline_invite", @user.id)
          if accept
            own_role.create!
            record("join", @user.id)
          end
        end
      end
      { changed: true }
    end

    private

    def candidates
      Syrus::Host::UserRecord.where(id: @policy.audience.last).where.not(id: Responder.where(incident: @incident).select(:user_id))
    end

    def record(operation, id)
      ParticipationEvent.create!(incident: @incident, operation:, target: "user-#{id}", **@actor)
    end
  end
end
