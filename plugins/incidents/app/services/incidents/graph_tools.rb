module Incidents
  class GraphTools < Graphs
    POINT_PAGE = 100
    HISTORY_PAGE = 20

    def snapshots(**options)
      page = list(**options)
      receipt(page, page.fetch(:graphs) { [ page.fetch(:graph) ] })
    end

    def index(before: nil)
      page = list(before:)
      page[:graphs].each do |graph|
        graph["series"] = graph.fetch("series").map { |line| line.except("points").merge("count" => line["points"].size) }
      end
      receipt(page, page[:graphs])
    end

    def read(id:, version: nil, offset: 0, limit: POINT_PAGE)
      raise Decisions::Invalid unless offset.is_a?(Integer) && offset >= 0 && limit.is_a?(Integer) && limit.between?(1, POINT_PAGE)
      raise Decisions::Invalid if version.nil? && offset.positive?
      raise Decisions::Invalid unless version.nil? || positive?(version)

      root = entries.where.not(body: nil).find(number(id))
      latest = versions(root.id).order(version: :desc).first!
      graph = (version ? versions(root.id).find_by!(version: number(version)) : latest).projection
      count = graph["series"].map { |line| line["points"].size }.max
      raise Decisions::Invalid if offset >= count

      graph["series"].each { |line| line["points"] = line["points"].slice(offset, limit) || [] }
      receipt({ graph:, latest: latest.version, audience: audience_revision, writable: publishable?,
        archived: latest.snapshot["archived"], next_offset: (offset + limit if offset + limit < count) }, [ graph ])
    end

    def revisions(id:, before: nil, limit: HISTORY_PAGE)
      raise Decisions::Invalid unless limit.is_a?(Integer) && limit.between?(1, HISTORY_PAGE)

      root = entries.where.not(body: nil).find(number(id))
      latest = versions(root.id).maximum(:version) || raise(ActiveRecord::RecordNotFound)
      rows = history(root, before:, limit: limit + 1)
      cursor = rows[limit - 1]["cursor"] if rows.size > limit
      page = rows.first(limit).map { |row| row.except("cursor") }
      receipt({ versions: page, next_before: cursor, latest:, audience: audience_revision, writable: publishable? },
        page.map { |row| row.merge("id" => root.id) })
    end

    def publish_full(**fields) = save(full: true, **fields)

    def save(full: false, **fields)
      raise Decisions::Invalid if fields.to_json.bytesize > 64.kilobytes
      raise Decisions::Invalid if fields.key?(:id) && !positive?(fields[:id])
      raise Decisions::Invalid if fields.key?(:restore_version) && !positive?(fields[:restore_version])

      # Reject unauthorized file reads before storage I/O. Publication repeats
      # these checks under the incident lock, including for identical retries.
      if fields.key?(:media_id)
        raise Decisions::Forbidden unless publishable?
        raise Decisions::Conflict unless fields[:audience] == audience_revision
      end
      batch = GraphBatch.new(fields.deep_stringify_keys, @incident, @agent) unless full || fields[:archive] || fields[:restore_version]
      result = publish_from_tool(**fields, batch:)
      receipt(result, [ result ])
    end

    def archive(**fields) = save(**fields, archive: true)

    private

    def receipt(payload, rows)
      links = rows.map { |row| [ row.fetch("id"), row.fetch("version") ] }
      payload[:incident] = @incident.display_id
      if @actor[:chat_session_id]
        payload[:private_card] = Syrus::Host::McpTools.private_card(@actor[:chat_session_id], "incidents.graphs", [ @incident.id, links ])
      end
      payload
    end
  end
end
