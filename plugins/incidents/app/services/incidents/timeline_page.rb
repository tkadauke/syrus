module Incidents
  class TimelinePage
    LIMIT = 25
    ACTOR = %i[actor_kind user_id coworker_id run_id].freeze

    def initialize(incident, scope, actor, responding, can_redact)
      @incident, @scope, @actor = incident, scope, actor
      @responding, @can_redact = responding, can_redact
    end

    def read(before: nil, digest: false, entry_id: nil, comments: false)
      raise Decisions::Invalid unless [ true, false ].include?(digest) && [ true, false ].include?(comments) && !(digest && comments)
      raise Decisions::Invalid unless entry_id.nil? || (entry_id.is_a?(Integer) && entry_id.positive?)

      @cursor = decode(before) if before
      entries = TimelineEntry.where(incident: @incident).preload(:graph_snapshots, upload: { file_attachment: :blob })
      entries = entries.where(event: false) if comments
      entries = entries.where(event: true).or(entries.where(highlighted: true)) if digest
      if entry_id
        parent = entries.find(entry_id)
        entries = entries.where(parent_id: parent.id)
      end
      rows = batch(entries, :occurred_at, 0) { |row| discussion(row) }
      rows.concat(audit(digest)) unless parent || comments
      rows.sort_by! { |row| row.fetch(:key) }.reverse!
      cursor = rows[LIMIT - 1][:key].join("/") if rows.size > LIMIT
      items = rows.first(LIMIT).map { |row| row.except(:key) }
      items.unshift(discussion(parent)) if parent
      { items:, next_before: cursor, responding: @responding, can_redact: @can_redact,
        readers: DecisionPolicy.new(@incident, {}).audience.last.size }
    end

    private

    def decode(value)
      raise Decisions::Invalid unless value.is_a?(String) && value.match?(%r{\A-?\d{1,18}/[0-3]/\d{1,18}\z})

      micros, source, id = value.split("/").map(&:to_i)
      [ Time.at(Rational(micros, 1_000_000)).utc, source, id ]
    end

    # Merge bounded keyset pages, including ties across different audit tables.
    def batch(relation, column, source)
      if @cursor
        time, stream, id = @cursor
        table = relation.klass.arel_table
        cutoff = table[column].lt(time)
        cutoff = table[column].lteq(time) if source < stream
        cutoff = cutoff.or(table[column].eq(time).and(table[:id].lt(id))) if source == stream
        relation = relation.where(cutoff)
      end
      relation.order(column => :desc, id: :desc).limit(LIMIT + 1).map do |row|
        time = row.public_send(column)
        yield(row).merge(key: [ (time.to_r * 1_000_000).to_i, source, row.id ],
          occurred_at: time, recorded_at: row.created_at)
      end
    end

    def audit(digest)
      events = DecisionEvent.joins(:decision_request).preload(:decision_request)
      decisions = events.where(incident_decision_requests: { incident_id: @incident.id })
        .or(events.where(result_incident_id: @incident.id))
        .merge(DecisionRequest.with_readable_target(@scope.repositories))
      team = ParticipationEvent.where(incident: @incident).where.not(operation: %w[subscribe unsubscribe])
      if digest
        decisions = decisions.where(outcome: %w[accepted recorded attached])
        team = team.where(operation: "handover")
      end
      rows = batch(decisions, :created_at, 1) do |row|
        request = row.decision_request
        # Filing evidence belongs to the original proposal audience.
        next row.slice(*ACTOR).symbolize_keys.merge(operation: request.action, outcome: row.outcome) unless request.incident_id

        fields = request.proposal.slice("summary", "hypotheses", "level", "intervention", "next_action", "verification", "outcome")
        row.slice(*ACTOR).symbolize_keys.merge(operation: request.action, outcome: row.outcome,
          request_id: request.id, fields: SharedText.fields(fields), evidence: SharedText.redact(request.evidence))
      end
      rows.concat(batch(team, :created_at, 2) do |row|
        row.slice(*ACTOR, :operation, :previous_lead, :target).symbolize_keys.merge(reason: SharedText.redact(row.reason))
      end)
      changes = TimelineChange.joins(:timeline_entry).where(incident_timeline_entries: { incident_id: @incident.id })
      changes = changes.where(operation: "redact") if digest
      rows.concat(batch(changes, :created_at, 3) do |row|
        row.slice(*ACTOR, :operation, :reason).symbolize_keys.merge(target_id: row.timeline_entry_id,
          previous_body: SharedText.redact(row.previous_body))
      end)
    end

    def discussion(row)
      graph = row.body && (row.graph_revision || row.graph_snapshots.any?)
      row.slice(*ACTOR, :parent_id, :highlighted, :suggested, :occurred_at).symbolize_keys.merge(
        entry_id: row.id, version: row.lock_version, recorded_at: row.created_at, operation: row.event? ? "event" : "comment",
        media: row.body && row.upload&.metadata, body: SharedText.redact(row.body), backdated: row.occurred_at < row.created_at,
        graph_id: row.graph_root_id || (row.id if graph),
        graph_version: (row.graph_revision&.fetch("version") || 1 if graph),
        editable: row.body.present? && !graph && row.slice(*@actor.keys) == @actor.stringify_keys && (!row.event? || @responding))
    end
  end
end
