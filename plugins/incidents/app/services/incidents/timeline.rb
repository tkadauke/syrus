module Incidents
  class Timeline < Participation
    HUMAN = %w[comment event edit highlight unhighlight redact].freeze
    AGENT = %w[comment event edit suggest].freeze
    REASONS = %w[secret personal confidential].freeze

    def page(**args)
      TimelinePage.new(@incident, @scope, @actor, responding?, can_redact?).read(**args)
    rescue ArgumentError
      raise Decisions::Invalid
    end

    def publish!(operation: nil, response_revision: nil, **args)
      raise Decisions::Forbidden unless (@agent ? AGENT : HUMAN).include?(operation)

      with_write_access(response_revision) do
        entry = send("#{operation}!", **args)
        { entry_id: entry.id, version: entry.lock_version }
      end
    rescue ArgumentError, TypeError
      raise Decisions::Invalid
    end

    private

    def with_write_access(response_revision = nil)
      Incident.uncached do
        @incident.with_lock do
          @policy.lock_access!(@user)
          raise Decisions::Forbidden unless @scope.scope.exists?(id: @incident.id)

          if !response_revision.nil? && (@incident.merged_into_id || response_revision != @policy.response_revision)
            raise Decisions::Conflict
          end

          authorize_agent_write! if @agent
          yield
        end
      end
    end

    def entries = TimelineEntry.where(incident: @incident)

    def can_redact?
      !@agent && responding? && writable.exists?(id: @incident.incident_repositories.select(:repository_id))
    end

    def clean(body)
      raise Decisions::Invalid unless body.is_a?(String) && body.present? && body.bytesize <= 16_000

      SharedText.redact(body)
    end

    def comment!(body:, parent_id: nil)
      unless parent_id.nil?
        raise Decisions::Invalid unless parent_id.is_a?(Integer)
        entries.find(parent_id)
      end
      create!(body, parent_id: parent_id)
    end

    def event!(body:, occurred_at: nil)
      raise Decisions::Forbidden unless responding?
      raise Decisions::Invalid unless occurred_at.nil? || occurred_at.is_a?(String)

      create!(body, event: true, time: occurred_at && Time.zone.rfc3339(occurred_at))
    end

    def create!(body, time: nil, **attrs)
      now = Time.current
      raise Decisions::Invalid if time && (time > now || time.utc.year < 1000)

      entry = entries.create!(**@actor, **attrs, body: clean(body), created_at: now, occurred_at: time || now)
      entry.sync_mentions!(@policy.audience.last)
      entry
    end

    def revise!(operation, entry_id:, version:, reason: nil)
      raise Decisions::Invalid unless entry_id.is_a?(Integer) && version.is_a?(Integer)

      entry = entries.lock.find(entry_id)
      raise Decisions::Conflict unless entry.lock_version == version && entry.body

      yield entry
      raise Decisions::Conflict unless entry.changed?

      previous = entry.body_in_database if entry.body_changed? && entry.body
      entry.timeline_changes.create!(**@actor, operation: operation, previous_body: previous, reason: reason)
      entry.save!
      entry.sync_mentions!(@policy.audience.last) if entry.saved_change_to_body?
      entry
    end

    def edit!(entry_id:, version:, body:)
      revise!("edit", entry_id:, version:) do |entry|
        raise Decisions::Forbidden if entry.graph_revision || entry.graph_snapshots.exists?
        raise Decisions::Forbidden unless entry.slice(*@actor.keys) == @actor.stringify_keys
        raise Decisions::Forbidden if entry.event? && !responding?

        text = clean(body)
        raise Decisions::Conflict if text == entry.body

        entry.assign_attributes(body: text, highlighted: false, suggested: false)
      end
    end

    def highlight!(entry_id:, version:)
      raise Decisions::Forbidden unless responding?

      revise!("highlight", entry_id:, version:) { |entry| entry.assign_attributes(highlighted: true, suggested: false) }
    end

    def unhighlight!(entry_id:, version:)
      raise Decisions::Forbidden unless responding?

      revise!("unhighlight", entry_id:, version:) { |entry| entry.assign_attributes(highlighted: false, suggested: false) }
    end

    def suggest!(entry_id:, version:)
      revise!("suggest", entry_id:, version:) do |entry|
        raise Decisions::Conflict if entry.highlighted?

        entry.suggested = true
      end
    end

    def redact!(entry_id:, version:, reason:)
      raise Decisions::Forbidden unless can_redact?
      raise Decisions::Invalid unless REASONS.include?(reason)

      revise!("redact", entry_id:, version:, reason:) do |entry|
        entry.upload&.redact!
        if entry.graph_revision || entry.graph_snapshots.exists?
          root = entry.graph_root_id || entry.id
          family = entries.where(id: root).or(entries.where(graph_root_id: root))
          GraphSnapshot.where(timeline_entry_id: root).delete_all
          TimelineChange.where(timeline_entry_id: family.select(:id)).update_all(previous_body: nil)
          # Keep the actor, timestamps and consumed request keys. The selected
          # event goes through revise! so one redaction creates one audit marker.
          family.where.not(id: entry.id).update_all(body: nil, graph_root_id: root, graph_revision: nil, highlighted: false, suggested: false)
          entry.graph_root_id = root
          entry.graph_revision = nil
        end
        entry.timeline_changes.update_all(previous_body: nil)
        entry.assign_attributes(body: nil, suggested: false, highlighted: false)
      end
    end
  end
end
