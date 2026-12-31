module Incidents
  class FollowUps < Work
    def outstanding
      page = list
      { follow_ups: page[:follow_ups].select { |item| item[:outstanding] }, owners: page[:owners] }
    end

    def propose(proposal_slug:, owner_user_id:, due_on:)
      raise Decisions::Forbidden unless @actor[:chat_session_id]
      raise Decisions::Invalid unless proposal_slug.is_a?(String) && proposal_slug.present?

      mutate do
        proposal = Syrus::Host::ChatProposalRecord.where(chat_session_id: @actor[:chat_session_id],
          kind: "job", state: "proposed", slug: proposal_slug, repository_id: writable.select(:id)).lock.take!
        attrs = assignment(owner_user_id, due_on)
        row = items.find_or_initialize_by(chat_proposal_id: proposal.id)
        if row.new_record?
          row.update!(**attrs, repository_id: proposal.repository_id, author: @actor)
          @incident.touch
        elsif row.owner_user_id != owner_user_id || row.due_on != attrs[:due_on]
          raise Decisions::Conflict
        end
        row.project("proposal_pending", today: Time.current.in_time_zone(@user.time_zone).to_date)
      end
    rescue ActiveRecord::RecordNotUnique
      raise Decisions::Conflict
    end

    def decide(disposition:, link_id: nil, replacement_job_id: nil, follow_up_id: nil, owner_user_id: nil, due_on: nil, rationale: nil)
      mutate do
        raise Decisions::Invalid if link_id && follow_up_id

        if disposition == "attach"
          raise Decisions::Invalid if link_id || replacement_job_id || owner_user_id || due_on || rationale

          next attach_filed(follow_up_id)
        end

        link, target = preventive_link(link_id) if link_id
        prior = withdrawn(follow_up_id) if follow_up_id
        if replacement_job_id
          raise Decisions::Invalid unless disposition == "track" && replacement_job_id.is_a?(Integer)
          raise Decisions::Invalid unless prior || (link && %w[cancelled decision_needed].include?(FollowUp.outcome(target)))

          prior ||= items.find_or_initialize_by(work_link: link)
          prior.update!(disposition: "replaced", author: @actor)
          link = replacement(replacement_job_id)
        end
        attrs = decision_attributes(disposition, link, owner_user_id, due_on, rationale)
        row = link ? items.find_or_initialize_by(work_link: link) : (prior || items.new)
        row.update!(**attrs, disposition: FollowUp::DECISIONS.include?(disposition) ? disposition : nil,
          author: @actor)
        @incident.touch
        { id: row.id }
      end
    end

    private

    def attach_filed(id)
      raise Decisions::Invalid unless id.is_a?(Integer)
      raise Decisions::Conflict if @incident.merged_into_id

      item = items.where(work_link_id: nil, repository_id: @scope.repositories.select(:id)).find(id)
      proposal = Syrus::Host::ChatProposalRecord.where(id: item.chat_proposal_id, kind: "job",
        repository_id: item.repository_id, state: "confirmed").lock.take!
      raise Decisions::Invalid unless proposal.filed_at && proposal.job_id

      target = targets.resolve("job", proposal.job_id.to_s)
      raise ActiveRecord::RecordNotFound unless target && target[:repository_id] == item.repository_id

      { link_id: FollowUpFiling.link!(item, proposal.job_id, @actor).id }
    end

    def withdrawn(id)
      raise Decisions::Invalid unless id.is_a?(Integer)

      item = items.where(work_link_id: nil, repository_id: @scope.repositories.select(:id)).find(id)
      Syrus::Host::ChatProposalRecord.where(id: item.chat_proposal_id, repository_id: item.repository_id,
        state: %w[withdrawn rejected], job_id: nil).lock.take!
      item
    end

    def replacement(id)
      ref = id.to_s
      target = targets.resolve("job", ref) || raise(ActiveRecord::RecordNotFound)
      raise Decisions::Invalid unless %w[pending merged].include?(FollowUp.outcome(target))

      row = outgoing.for_target("job", ref).find_by(relationship: "prevents")
      raise Decisions::Conflict if row && items.exists?(work_link: row)

      row || outgoing.create!(target_type: "job", target_ref: ref, relationship: "prevents",
        target_key: Digest::SHA256.hexdigest(ref), author: @actor)
    end

    def preventive_link(id)
      raise Decisions::Invalid unless id.is_a?(Integer)

      link = outgoing.where(target_type: "job", relationship: "prevents").find(id)
      target = targets.resolve("job", link.target_ref) || raise(ActiveRecord::RecordNotFound)
      [ link, target ]
    end

    def decision_attributes(disposition, link, owner, due, reason)
      if disposition == "track"
        raise Decisions::Invalid unless link && reason.nil?

        return assignment(owner, due).merge(rationale: nil)
      end

      raise Decisions::Invalid unless FollowUp::DECISIONS.include?(disposition) && !due && !owner &&
        reason.is_a?(String) && reason.present? && reason.bytesize <= 4000
      raise Decisions::Forbidden if disposition == "accepted_risk" && @agent

      { owner_user_id: @user.id, due_on: nil, rationale: SharedText.redact(reason) }
    end

    def assignment(owner, due)
      raise Decisions::Invalid unless owner.is_a?(Integer) && owners.any? { |id, _| id == owner } &&
        due.is_a?(String) && /\A\d{4}-\d{2}-\d{2}\z/.match?(due)

      date = Date.iso8601(due)
      raise Decisions::Invalid if date.year < 1000

      { owner_user_id: owner, due_on: date }
    rescue Date::Error
      raise Decisions::Invalid
    end
  end
end
