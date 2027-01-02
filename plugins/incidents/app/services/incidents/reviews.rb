module Incidents
  class Reviews < Work
    PER_PAGE = 8

    def read(before: nil)
      raise Decisions::Invalid unless before.nil? || /\A[1-9]\d{0,17}\z/.match?(before.to_s)

      review = DecisionPolicy::Review.new(@incident, {})
      revision = review.response_revision
      draft = review.current
      work = list
      history = DecisionRequest.where(incident: @incident, action: %w[draft_review sign_off])
        .joins(:decision).where(incident_decision_events: { outcome: %w[accepted recorded] })
        .preload(:decision).order(id: :desc)
      history = history.where("incident_decision_requests.id < ?", before.to_i) if before
      rows = history.limit(PER_PAGE + 1).to_a
      if rows.size > PER_PAGE
        rows.pop
        next_before = rows.last.id
      end
      visibility = Visibility.new(rows.map(&:proposal), @user, @scope)
      current_draft = version(draft, visibility) if draft && rows.exclude?(draft)
      { revision: revision, current_id: draft&.id, editable: responding? && review.valid_state? && !@incident.merged_into_id,
        required: DecisionPolicy::Review.new(@incident, draft&.proposal || {}).required,
        planned: @incident.planned?, readers: @policy.audience.last.size,
        next_before: next_before, current_draft: current_draft,
        versions: rows.map { |row| version(row, visibility) }, suggestions: suggestions(work[:links]),
        choices: choices(work).keys, **work.slice(:follow_ups, :responding, :owners) }
    end

    def save(fields:, **args)
      record("draft_review", fields, **args)
    end

    def self.ready_ids(records, user, scope)
      drafts = DecisionPolicy::Review.current_drafts(records)
        .where.not(incident_id: DecisionRequest.pending.where(action: "reopen").where.not(incident_id: nil).select(:incident_id))
        .index_by(&:incident_id)
      candidates = records.select { |record| drafts.key?(record.id) }
      return [] if candidates.empty?

      peaks = ResponseHistory.peak_levels(candidates)
      complete = candidates.select do |record|
        fields = drafts.fetch(record.id).proposal
        DecisionPolicy::Review.new(record, fields).required(peak_level: peaks.fetch(record.id)).all? { |key| fields[key].present? }
      end
      planned, unplanned = complete.partition(&:planned?)
      return planned.map(&:id) if unplanned.empty?

      items = FollowUp.where(incident: unplanned).where.not(owner_user_id: nil)
      choices = selectable(project_follow_ups(user, scope, items))
      planned.map(&:id) | items.where(id: choices.keys).distinct.pluck(:incident_id)
    end

    def request(review_revision:, follow_up_id: nil, **args)
      raise Decisions::Invalid unless review_revision.is_a?(Integer)
      draft = DecisionPolicy::Review.drafts(@incident).find(review_revision)
      proposal = draft.proposal.merge("review_revision" => draft.id.to_s)
      unless @incident.planned?
        item = choices(list)[follow_up_id] || raise(Decisions::Invalid)
        proposal.merge!(self.class.decision_fields(items.find(item[:id])))
      end
      record("sign_off", proposal, **args)
    end

    # Keep the decision at signing time, even when an owner later replaces
    # the work. Never publish the linked target or its private rationale
    # outside the target's current audience.
    def self.decision_fields(item)
      { "follow_up_id" => item.id.to_s, "owner_user_id" => item.owner_user_id.to_s,
        "follow_up" => item.disposition || "track", "due_on" => item.due_on&.iso8601,
        "decision_reason" => SharedText.redact(item.rationale),
        "review_job" => item.work_link&.target_ref, "review_repository" => item.repository_id&.to_s }.compact
    end

    # Resolve historical targets in bulk, including links no longer in current work.
    class Visibility
      def initialize(proposals, user, scope = Policy.new(user))
        jobs = proposals.filter_map { |proposal| proposal["review_job"] }
        repositories = proposals.filter_map { |proposal| proposal["review_repository"] }.uniq
        @jobs = WorkTargets.new(user, scope).resolve_many("job", jobs)
        @repositories = scope.repositories.where(id: repositories).pluck(:id).map(&:to_s).to_set
      end

      def restricted?(proposal)
        job, repository = proposal.values_at("review_job", "review_repository")
        (job && !@jobs.key?(job)) || (repository && !@repositories.include?(repository))
      end

      def fields(proposal)
        fields = proposal.except("review_job", "review_repository")
        if restricted?(proposal)
          fields.except!("decision_reason", "owner_user_id", "due_on", "follow_up_id")
          fields["follow_up"] = "restricted"
        elsif (job = proposal["review_job"])
          fields["follow_up_job"] = "JOB-#{job}"
        end
        SharedText.fields(fields)
      end
    end

    private

    def record(action, proposal, revision:, rationale:, evidence:, idempotency_key:)
      raise Decisions::Invalid unless revision.is_a?(String) && idempotency_key.is_a?(String) && idempotency_key.present?

      row = Decisions.propose!(action: action, incident_id: @incident.id, proposal: proposal,
        response_revision: revision, rationale: rationale, evidence: evidence, agent: self,
        idempotency_key: Digest::SHA256.hexdigest([ @actor, idempotency_key ].to_json))
      { request_id: row.id, status: row.decision&.outcome || "pending" }
    end

    def choices(work) = self.class.selectable(work[:follow_ups])

    def self.selectable(items)
      items.select do |item|
        item[:id] && item[:owner_user_id] && (
          (FollowUp::DECISIONS.include?(item[:status]) && item[:rationale].present?) ||
          (item[:link_id] && item[:due_on] && %w[pending merged].include?(item[:status]))
        )
      end.index_by { |item| item[:id] }
    end

    def version(row, visibility)
      { id: row.id, signed: row.decision.outcome == "accepted", fields: visibility.fields(row.proposal),
        actor: row.decision.attribution, rationale: SharedText.redact(row.rationale), evidence: SharedText.redact(row.evidence) }
    end

    def suggestions(links)
      explicit = links.filter_map do |link|
        next unless %w[path component].include?(link[:target_type])

        { field: link[:target_type].pluralize, value: link[:target_ref].partition(":").last }
      end
      # Work already resolved these targets within the caller's delegated
      # scope. Limit snapshot reads and never project patch text.
      jobs = links.filter_map { |link| link[:target_ref] if link[:target_type] == "job" }
      versions = Syrus::Host::DiffReviews.versions.where(job_id: jobs, reason: "source_diff")
      latest = versions.group(:job_id).maximum(:id).values.max(5)
      paths = versions.where(id: latest).pluck(:files_snapshot).flatten(1).filter_map do |file|
        path = file["path"] if file.is_a?(Hash)
        next unless path.is_a?(String) && path.present? && path.bytesize <= 2048 && SharedText.redact(path) == path

        { field: "paths", value: path }
      end
      (explicit | paths).first(20)
    end
  end
end
