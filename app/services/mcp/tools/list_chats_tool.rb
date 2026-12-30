require "mcp"

module Mcp::Tools
  class ListChatsTool < MCP::Tool
    extend AuthorizationSupport
    singleton_class.prepend(AuthorizationSupport::ToolDispatch)
    tool_name "list_chats"

    description "List recent chat sessions in the global Syrus scope or a named coworker scope, optionally filtering by chat mode or attached Jobs."

    input_schema(
      properties: {
        scope: { type: "string", description: "Optional chat scope. Use global for regular Syrus chats or a coworker name for that coworker's chats. Defaults to global in regular chats and the current coworker in coworker chats." },
        mode: { type: "string", enum: ChatSession::MODES, description: "Optional chat mode filter: planning, coding, or local. Planning includes chats with no stored mode." },
        job_id: { type: "integer", description: "Optional attached Syrus Job id filter." },
        has_attached_jobs: { type: "boolean", description: "Optional filter for chats that do or do not have attached Jobs." },
        page: { type: "integer", description: "1-based page number. Defaults to 1, capped at 10,000." },
        per_page: { type: "integer", description: "Sessions per page. Defaults to 20, capped at 100." }
      }
    )

    class << self
      include ChatDiscoveryPayload

      def call(server_context:, page: 1, per_page: 20, mode: nil, job_id: nil, has_attached_jobs: nil, scope: nil)
        page = Mcp::Pagination.normalize_page(page)
        per_page = normalize_per_page(per_page)
        chat_scope = resolve_listing_scope(scope)
        return chat_scope if chat_scope.is_a?(MCP::Tool::Response)

        # Use the identity from the lookup that actually selected the chats.
        # The name may have changed hands since the invocation was claimed.
        reviewed = server_context.dig(:authorized_resource_scope, "scope")
        raise AuthorizationSupport::NotAccessible if reviewed && reviewed != chat_scope[:permission_scope]

        relation = accessible_chat_sessions_scope(include_authorized_coworker_chats: true)
          .where(chat_participants: { hidden_at: nil })
          .active
          .where(id: chat_scope.fetch(:chat_session_ids))
          .distinct
          .order(updated_at: :desc)
        relation = apply_mode_filter(relation, mode)
        return relation if relation.is_a?(MCP::Tool::Response)
        relation = apply_attached_job_filter(relation, job_id)
        return relation if relation.is_a?(MCP::Tool::Response)
        relation = apply_has_attached_jobs_filter(relation, has_attached_jobs)
        return relation if relation.is_a?(MCP::Tool::Response)

        total_count = relation.count
        sessions = relation
          .preload(:attached_repositories, attached_jobs: :repository)
          .offset((page - 1) * per_page)
          .limit(per_page)
          .to_a
        message_counts = message_counts_for(sessions)

        chats = sessions.map { |session| payload_for(session, message_count: message_counts.fetch(session.id, 0)) }
        McpToolPayloads::JobReferenceStatus.add!(chats.flat_map { |chat| chat[:attached_jobs] }, context: mcp_context)
        Mcp::Tools.success(
          chats: chats,
          pagination: {
            page: page,
            per_page: per_page,
            total_count: total_count,
            total_pages: (total_count.to_f / per_page).ceil,
            has_next_page: page * per_page < total_count
          },
          scope: chat_scope.fetch(:name)
        )
      end

      private

      def resolve_listing_scope(value)
        actor = mcp_context&.agent_actor
        requested = value.to_s.strip.presence || actor&.chat_listing_default_scope || "global"
        if requested.casecmp?("global")
          coworker_ids = ChatIdentityContributions.group_ownership(user: current_user)
            .flat_map { |group| Array(group["chat_session_ids"]) }
          return { name: "global", permission_scope: "global", chat_session_ids: current_user.accessible_chat_sessions.active.where.not(id: coworker_ids).select(:id) }
        end

        resolved = actor&.resolve_chat_listing_scope(requested) || contributed_listing_scope(requested)
        return resolved.symbolize_keys if resolved

        Mcp::Tools.invalid("scope must be global or the name of an accessible coworker")
      end

      def contributed_listing_scope(requested)
        matches = ChatIdentityContributions.group_ownership(user: current_user).flat_map do |group|
          Array(group["named_scopes"])
        end.select { |scope| scope["name"].to_s.casecmp?(requested) }
        return unless matches.one?

        { name: matches.first.fetch("name"), chat_session_ids: Array(matches.first["chat_session_ids"]) }
      end

      def normalize_per_page(value)
        value.to_i.clamp(1, 100)
      end

      def apply_mode_filter(scope, mode)
        mode = mode.to_s.strip.presence
        return scope unless mode
        return Mcp::Tools.invalid("mode must be one of: #{ChatSession::MODES.join(', ')}") unless ChatSession::MODES.include?(mode)

        return scope.where(mode: [ nil, "planning" ]) if mode == "planning"

        scope.where(mode: mode)
      end

      def apply_attached_job_filter(scope, job_id)
        return scope if job_id.nil? || job_id.to_s.strip.empty?

        id = Integer(job_id, exception: false)
        return Mcp::Tools.invalid("job_id must be a positive integer") unless id&.positive?

        scope.joins(:job_attachments).where(chat_attachments: { attachable_id: id })
      end

      def apply_has_attached_jobs_filter(scope, value)
        boolean = normalize_boolean(value, "has_attached_jobs")
        return boolean if boolean.is_a?(MCP::Tool::Response)
        return scope if boolean.nil?

        boolean ? scope.joins(:job_attachments).distinct : scope.where.missing(:job_attachments)
      end

      def normalize_boolean(value, name)
        return nil if value.nil?
        return value if value == true || value == false

        normalized = value.to_s.strip.downcase
        return true if normalized == "true"
        return false if normalized == "false"

        Mcp::Tools.invalid("#{name} must be true or false")
      end

      def message_counts_for(sessions)
        ids = sessions.map(&:id)
        return {} if ids.empty?

        ChatMessage.where(chat_session_id: ids).group(:chat_session_id).count
      end

      def payload_for(session, message_count:)
        repository = session.repository

        {
          id: session.id,
          title: session.title.presence || ChatSession.fallback_title_for(repository),
          message_count: message_count,
          updated_at: session.updated_at.iso8601
        }.merge(chat_discovery_payload(session))
      end
    end
  end
end
