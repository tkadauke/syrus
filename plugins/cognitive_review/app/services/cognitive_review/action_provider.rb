module CognitiveReview
  class ActionProvider
    KEY = "notes"

    def self.identity(note)
      { type: "review_note", id: "#{note.job_id}:#{note.id}", revision: note.updated_at.iso8601(6) }
    end

    # Project the review policy onto visible jobs before pagination. Writes
    # authorize the selected job again through the review controller policy.
    def self.reviewable_jobs(user)
      jobs = Syrus::Host::Jobs.visible_to(user)
      return jobs if user.admin?

      repos = Syrus::Host::Repositories
      writers = repos.writable_by(user)
      two_person = repos.where(review_policy: "two_person")
      final = repos.where(review_policy: "final_say").joins(:repository_final_approvers)
        .where(repository_final_approvers: { user_id: user.id })
      jobs.where(repository_id: writers.select(:id))
        .or(jobs.where("COALESCE(jobs.owner_user_id, jobs.user_id) = ?", user.id))
        .or(jobs.where(repository_id: two_person.select(:id)).where.not(user_id: user.id))
        .or(jobs.where(repository_id: final.select(:id)))
    end

    def self.notes(user)
      Note.where(job_id: reviewable_jobs(user).select(:id)).where.not(state: "dismissed")
    end

    # Comment coverage can span diff versions and cannot be expressed by the
    # open state alone. Continue past covered ranges until the picker is full.
    def self.uncovered(scope, context, limit)
      records = []
      scope.open_debt.find_in_batches(batch_size: context.limit, order: :desc) do |batch|
        return [] if context.cancelled?

        records.concat(Note.open_for_pr_debt(batch))
        break if records.size >= limit
      end
      records.first(limit)
    end

    def self.discover(context)
      target = context.current
      scope = notes(context.user)
      if target&.dig(:type) == "review_note"
        job_id, id = target[:id].split(":")
        note = scope.find_by(job_id:, id:)
        return {} unless note && identity(note) == target

        open_note = Note.open_for_pr_debt([ note ]).any?
      else
        return {} unless scope.exists?

        open_note = uncovered(scope, context, 1).any?
      end
      rows = { "reply" => true, "discuss" => true }
      rows["acknowledge"] = true if open_note
      rows
    end

    def self.lookup(key, query, context)
      term = "%#{Note.sanitize_sql_like(query)}%"
      scope = notes(context.user).includes(:job).where("title LIKE ? OR path LIKE ?", term, term)
      records = key == "acknowledge" ? uncovered(scope, context, context.limit) : scope.order(id: :desc).limit(context.limit)
      records.map do |note|
        identity(note).merge(label: "#{note.job.slug} · ##{note.id} · #{note.path}:#{note.start_line} · #{note.title}".truncate(240))
      end
    end
  end
end
