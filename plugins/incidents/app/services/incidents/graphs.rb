module Incidents
  class Graphs < Timeline
    PAGE = 5

    def list(before: nil)
      raise Decisions::Invalid unless before.nil? || before.is_a?(String) && before.match?(/\A[1-9]\d{0,17}\z/)

      rows = GraphSnapshot.joins(:timeline_entry).merge(entries.where.not(body: nil)).order(id: :desc)
      rows = rows.where(id: ...before.to_i) if before
      page = rows.limit(PAGE + 1).to_a
      { graphs: page.first(PAGE).map(&:projection), next_before: (page[PAGE - 1].id if page.size > PAGE),
        audience: audience_revision, writable: publishable? }
    end

    def publish_graph(payload)
      data = GraphImport.new.parse(payload)
      with_write_access do
        raise Decisions::Forbidden unless publishable?
        raise Decisions::Conflict unless payload["audience"] == audience_revision

        now = Time.current
        summary = I18n.t("incidents.graph_import", title: data[:title])
        entry = entries.create!(**@actor, event: true, created_at: now, occurred_at: now, body: summary)
        snapshot = data.merge(**@actor, author: SharedText.redact(@user.name), change_summary: summary)
        GraphSnapshot.create!(timeline_entry: entry, version: 1, snapshot: snapshot).projection
      end
    end

    private

    def publishable?
      !@agent && !@incident.merged_into_id && responding? &&
        writable.exists?(id: @incident.incident_repositories.select(:repository_id))
    end

    def audience_revision
      Digest::SHA256.hexdigest([ @incident.id, @policy.audience ].to_json)
    end
  end
end
