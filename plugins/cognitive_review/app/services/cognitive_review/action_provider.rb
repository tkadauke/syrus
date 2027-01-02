module CognitiveReview
  class ActionProvider
    KEY = "notes"

    def self.identity(note)
      { type: "review_note", id: "#{note.job_id}:#{note.id}", revision: note.updated_at.iso8601(6) }
    end

    def self.notes(user)
      Note.where(job_id: Syrus::Host::Jobs.visible_to(user).select(:id)).where.not(state: "dismissed").includes(job: :repository)
    end

    def self.allowed(records, context)
      policies = {}
      records.select do |note|
        break [] if context.cancelled?

        policies.fetch(note.job_id) { policies[note.job_id] = Pundit.policy!(context.user, note.job).review? }
      end
    end

    def self.discover(context)
      target = context.current
      scope = notes(context.user)
      if target&.dig(:type) == "review_note"
        job_id, id = target[:id].split(":")
        note = scope.find_by(job_id:, id:)
        return {} unless note && identity(note) == target
        scope = [ note ]
      else
        scope = scope.order(id: :desc).limit(context.limit)
      end
      records = allowed(scope, context)
      return {} if records.empty?

      rows = { "reply" => true, "discuss" => true }
      rows["acknowledge"] = true if Note.open_for_pr_debt(records).any?
      rows
    end

    def self.lookup(key, query, context)
      term = "%#{Note.sanitize_sql_like(query)}%"
      scope = notes(context.user).where("title LIKE ? OR path LIKE ?", term, term)
      scope = scope.open_debt if key == "acknowledge"
      records = allowed(scope.order(id: :desc).limit(context.limit), context)
      records = Note.open_for_pr_debt(records) if key == "acknowledge"
      records.map do |note|
        identity(note).merge(label: "#{note.job.slug} · ##{note.id} · #{note.path}:#{note.start_line} · #{note.title}".truncate(240))
      end
    end
  end
end
