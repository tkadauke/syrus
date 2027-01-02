module Incidents
  class Graphs < Timeline
    PAGE = 5
    CONTENT = %w[title caption source plot unit pinned impact markers milestones].freeze

    def list(before: nil, graph: nil, version: nil, pinned: false)
      access = { audience: audience_revision, writable: publishable? }
      if graph
        root = entries.where.not(body: nil).find(number(graph))
        latest = versions(root.id).order(version: :desc).first!
        selected = version ? versions(root.id).find_by!(version: number(version)) : latest
        return access.merge(graph: selected.projection, latest: latest.version,
          archived: latest.snapshot.fetch("archived", false), history: history(root))
      end
      raise Decisions::Invalid if version

      roots = entries.where.not(body: nil).where(id: GraphSnapshot.where(version: 1).select(:timeline_entry_id))
      if pinned
        heads = GraphSnapshot.where(timeline_entry_id: roots.select(:id)).group(:timeline_entry_id).select("MAX(id)")
        roots = roots.where(id: GraphSnapshot.where(id: heads)
          .where("JSON_EXTRACT(snapshot, '$.pinned') = true AND JSON_EXTRACT(snapshot, '$.archived') = false").select(:timeline_entry_id))
      end
      roots = roots.where(id: ...number(before)) if before
      ids = roots.order(id: :desc).limit(PAGE + 1).ids
      heads = GraphSnapshot.where(timeline_entry_id: ids.first(PAGE)).group(:timeline_entry_id).maximum(:id)
      graphs = GraphSnapshot.where(id: heads.values).order(timeline_entry_id: :desc)
      access.merge(graphs: GraphSnapshot.projections(graphs), next_before: (ids[PAGE - 1] if ids.size > PAGE))
    end

    def publish_from_tool(batch: nil, **fields)
      raise Decisions::Invalid unless @agent && fields[:idempotency_key].present? && fields[:expected_version].is_a?(Integer)

      publish_graph(fields.deep_stringify_keys, batch:).slice("id", "version", "created_at")
    end

    def publish_graph(payload, batch: nil)
      raise Decisions::Invalid unless payload.is_a?(Hash)
      root = payload["id"]
      expected = payload["expected_version"]
      if payload.key?("id")
        raise Decisions::Invalid unless positive?(root) && positive?(expected) && payload["idempotency_key"]
      elsif payload.key?("expected_version") && (!expected.is_a?(Integer) || !expected.zero?)
        raise Decisions::Invalid
      end
      key = request_key(payload["idempotency_key"])
      digest = Digest::SHA256.hexdigest(canonical(payload).to_json) if key
      restore = payload["restore_version"]
      archive = payload["archive"]
      raise Decisions::Invalid if restore && (!positive?(restore) || archive)
      raise Decisions::Invalid if (archive || restore) && !root
      raise Decisions::Invalid if archive && archive != true
      data = GraphImport.new.parse(payload).deep_stringify_keys unless restore || archive || batch

      with_write_access do
        raise Decisions::Forbidden unless publishable?
        raise Decisions::Conflict unless payload["audience"] == audience_revision

        batch&.verify!
        if key && (record = entries.find_by(graph_request: key))
          raise Decisions::Conflict unless record.body && record.graph_revision["digest"] == digest

          next versions(record.graph_root_id || record.id).find_by!(version: record.graph_revision["version"]).projection
        end

        if root
          entries.where.not(body: nil).find(root)
          head = versions(root).order(version: :desc).first!
          raise Decisions::Conflict unless expected == head.version && (restore || !head.snapshot["archived"])
          original = restore ? versions(root).find_by!(version: restore) : head
          data = batch.build(head) if batch
          if data
            %w[pinned impact markers].each do |field|
              data[field] = original.snapshot[field] if !payload.key?(field) && original.snapshot.key?(field)
            end
          else
            data = original.snapshot.slice(*CONTENT)
          end
          if !data.key?("series") || data["series"] == original.series
            data.delete("series")
            data["series_version"] = original.snapshot.fetch("series_version", original.version)
          end
        end
        data = batch.build(nil) if !root && batch
        unless archive || restore
          data["milestones"] = GraphOverlays.capture(@incident) if data.fetch("impact", true)
        end
        summary = change_summary(payload, data, batch)
        publish(root, expected.to_i + 1, data, summary, key, digest, !!archive)
      end
    end

    private

    def publish(root, version, data, summary, key, digest, archived)
      now = Time.current
      author = SharedText.redact(@user.name) unless @agent
      snapshot = data.merge(@actor.slice(*TimelinePage::ACTOR).stringify_keys, "author" => author, "change_summary" => summary, "archived" => archived)
      lines = data["series"] || versions(root).find_by!(version: data["series_version"]).series
      metadata = { version:, digest:, author:, series_count: lines.size, point_count: lines.sum { |line| line["points"].size } }
      event = entries.create!(**@actor, event: true, created_at: now, occurred_at: now, body: summary,
        graph_root_id: root, graph_revision: metadata, graph_request: key)
      GraphSnapshot.create!(timeline_entry_id: root || event.id, version:, snapshot:, created_at: now).projection
    end

    def change_summary(payload, data, batch)
      return I18n.t("incidents.graph_import", title: data.fetch("title")) unless payload["id"]
      return I18n.t("incidents.graph_archive") if payload["archive"]
      return I18n.t("incidents.graph_restore", version: payload["restore_version"]) if payload["restore_version"]

      summary = payload["change_summary"]
      if summary.nil? || summary == ""
        return I18n.t("incidents.graph_append", count: batch.appended) if batch && batch.appended.positive?
        return I18n.t("incidents.graph_edit")
      end

      raise Decisions::Invalid unless summary.is_a?(String) && summary.length <= 300

      clean(summary.strip)
    end

    def history(root, before: nil, limit: nil)
      events = entries.where(graph_root_id: root.id).or(entries.where(id: root.id))
      events = events.where(id: ...number(before)) if before
      events.order(id: :desc).limit(limit).map do |event|
        metadata = event.graph_revision || legacy_metadata(root)
        fields = SharedText.fields(metadata.except("digest"))
        fields["cursor"] = event.id if limit
        fields.merge(event.slice(*TimelinePage::ACTOR, :created_at),
          "change_summary" => SharedText.redact(event.body))
      end
    end

    def legacy_metadata(root)
      first = versions(root.id).find_by!(version: 1)
      { "version" => 1, "author" => first.snapshot["author"], "series_count" => first.series.size,
        "point_count" => first.series.sum { |line| line["points"].size } }
    end

    def versions(id) = GraphSnapshot.where(timeline_entry_id: id)

    def number(value)
      return value if positive?(value)

      raise Decisions::Invalid unless value.is_a?(String) && value.match?(/\A[1-9]\d{0,17}\z/)

      value.to_i
    end

    def positive?(value) = value.is_a?(Integer) && value.between?(1, 10**18 - 1)

    # JSON object order can change when a client retries the same request.
    def canonical(value)
      return value.sort.to_h.transform_values { |item| canonical(item) } if value.is_a?(Hash)
      return value.map { |item| canonical(item) } if value.is_a?(Array)

      value
    end

    def request_key(value)
      return if value.nil?
      raise Decisions::Invalid unless value.is_a?(String) && value.present? && value.bytesize <= 128

      Digest::SHA256.hexdigest([ @incident.id, @actor, value ].to_json)
    end

    def publishable?
      !@incident.merged_into_id && responding? && (!@agent || WRITE_ROLES.include?(@agent.role)) &&
        writable.exists?(id: @incident.incident_repositories.select(:repository_id))
    end

    def audience_revision
      Digest::SHA256.hexdigest([ @incident.id, @policy.audience ].to_json)
    end
  end
end
