require "mcp"

module Mcp::Tools
  class ListEpicsTool < MCP::Tool
    extend EpicToolSupport

    tool_name "list_epics"

    description "List Epics across all the current user's repositories from Syrus's database."

    input_schema(
      properties: {
        state: { type: "string", description: "Epic state. Omit to return all non-archived Epics." },
        limit: { type: "integer", description: "Maximum Epics to return. Defaults to 20, capped at 100." }
      }
    )

    class << self
      def call(server_context:, state: nil, limit: 20)
        chat_session = server_context.fetch(:chat_session)
        state = state.to_s.presence
        return Mcp::Tools.invalid("state must be one of #{Epic::STATES.join(", ")}") if state && !Epic::STATES.include?(state)

        scope = (chat_session.user.admin? ? Epic.all : Epic.accessible_to(chat_session.user))
          .order(created_at: :desc, id: :desc)
        scope = state ? scope.where(state: state) : scope.where.not(state: Epic::ARCHIVED_STATE)

        epics = scope.limit(normalize_limit(limit)).preload(:repository).to_a
        children = Job.visible_to(chat_session.user, scope: Job.where(epic_id: epics.map(&:id)))
        counts = Hash.new { |hash, id| hash[id] = Hash.new(0) }
        children.group(:epic_id, :state).count.each { |(id, state), count| counts[id][state] = count }

        Mcp::Tools.success(epics: epics.map { |epic| epic_payload(epic, counts[epic.id]) })
      end

      private

      def normalize_limit(value)
        value.to_i.clamp(1, 100)
      end

      def epic_payload(epic, counts)
        total = counts.values.sum
        {
          id: epic.id,
          repository_slug: epic.repository&.slug,
          title: epic.title.to_s,
          description: truncated_description(epic),
          state: epic.state,
          work_status: App::WorkStatus.epic(epic.state, landing: counts["landing"].positive?),
          child_job_count: total,
          open_job_count: total - counts["closed"],
          created_at: epic.created_at&.iso8601
        }
      end
    end
  end
end
