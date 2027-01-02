require "base64"

module Mcp
  module Tools
    class TransientDatabaseContention < StandardError; end

    HEAD_TAIL_BYTES = 4.kilobytes

    class CurrentMessage
      def initialize(chat_session)
        @chat_session = chat_session
      end

      def update_columns(attributes)
        message&.update_columns(attributes)
      end

      def id
        message&.id
      end

      private

      def message
        @chat_session.messages.where(role: "assistant").order(created_at: :desc, id: :desc).first
      end
    end

    class << self
      def run_from_context(server_context)
        with_database_connection do
          run_id = server_context[:run_id] || server_context[:run]&.id
          Run.find(run_id)
        end
      end

      def with_database_connection
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          connection.verify! if connection.respond_to?(:verify!)
          yield
        end
      end

      # Append a JobLog row from the sidecar process. Same shape as
      # RunJob#log so MCP-driven lines blend into the rest of the
      # transcript and broadcast live via JobLog#broadcasts_to.
      def write_log(run, chunk)
        with_database_connection do
          JobLog.append!(run: run, chunk: chunk)
        end
      end

      def private_card(chat_id, namespace, reference)
        ToolTranscriptFilter.issue(chat_id, namespace, reference)
      end

      def private_card_reference(chat_id, namespace, token)
        owner, reference = ToolTranscriptFilter.resolve(chat_id, token)
        reference if namespace == owner
      end

      def success(payload)
        MCP::Tool::Response.new([ { type: "text", text: JSON.generate(payload) } ])
      end

      def image_result(jpeg:, text: nil, mime_type: "image/jpeg")
        content = [ { type: "image", data: Base64.strict_encode64(jpeg), mimeType: mime_type } ]
        content << { type: "text", text: text } if text.present?
        MCP::Tool::Response.new(content)
      end

      def invalid(reason)
        MCP::Tool::Response.new([ { type: "text", text: "Error: #{reason}" } ], error: true)
      end

      def transient_database_contention(message)
        MCP::Tool::Response.new(
          [ { type: "text", text: JSON.generate({
            error: {
              code: "temporary_database_contention",
              message: message,
              retryable: true
            }
          }) } ],
          error: true
        )
      end

      def permission_rules_unavailable
        MCP::Tool::Response.new(
          [ { type: "text", text: JSON.generate({
            error: {
              code: "permission_rules_unavailable",
              message: "Permission rules could not be read. Retry the tool call.",
              retryable: true
            }
          }) } ],
          error: true
        )
      end

      def unauthorized(message)
        MCP::Tool::Response.new([ { type: "text", text: "Unauthorized: #{message}" } ], error: true)
      end

      def not_authorized(**details)
        MCP::Tool::Response.new([ { type: "text", text: JSON.generate({ error: "not_authorized" }.merge(details.compact)) } ], error: true)
      end

      # A coworker refused a tool it can name gets the capability's state and a
      # machine-readable next action (request_permission payload, or owner
      # remediation when permission alone cannot help). Anything else gets the
      # bare refusal.
      def not_authorized_for(context, tool_name)
        return not_authorized unless context&.role.in?([ AgentRole::COWORKER_CHAT, AgentRole::COWORKER ])

        result = Permissions::CoworkerCapabilityDiscovery.new(context).for_tool(tool_name)
        return not_authorized unless result

        not_authorized(tool_name: tool_name.to_s, capability: result.capability, state: result.state,
          lock_reason: result.lock_reason, blocker: result.blocker, next_action: result.next_action)
      rescue StandardError => error
        Rails.logger.warn("[Mcp::Tools] not_authorized next action unavailable: #{error.class}: #{error.message}")
        not_authorized
      end

      def fresh_active_goal(chat_session)
        chat_session.association(:active_goal).reload
        chat_session.active_goal
      end

      def tool_error(reason)
        MCP::Tool::Response.new([ { type: "text", text: reason } ], error: true)
      end

      def exception_response(exception)
        if exception.is_a?(TransientDatabaseContention)
          return transient_database_contention(
            "The confirmation could not be created because Syrus is temporarily busy. Please retry the tool call."
          )
        end

        tool_error("Tool failed with #{exception.class}. This is an unexpected Syrus tool error; report it to the operator and retry only after the underlying bug is fixed.")
      end

      def database_error(exception, operation:)
        message = (exception.cause&.message.presence || exception.message).to_s.truncate(500)
        MCP::Tool::Response.new(
          [ { type: "text", text: JSON.generate({
            error: {
              code: "database_error",
              message: "#{operation} could not query the database.",
              retryable: true,
              diagnostics: { exception: exception.class.name, database_message: message }
            }
          }) } ],
          error: true
        )
      end

      def with_execution_authority(response, authority)
        response.define_singleton_method(:execution_authority) { authority }
        response
      end

      def utf8(text)
        string = text.to_s
        if string.encoding == Encoding::ASCII_8BIT
          string.dup.force_encoding(Encoding::UTF_8).scrub("")
        else
          string.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "")
        end
      end

      def truncate_text(text, max_bytes)
        text = text.to_s
        return { text: text, truncated: false, bytes: text.bytesize } if text.bytesize <= max_bytes

        {
          text: safe_byteslice(text, 0, max_bytes),
          truncated: true,
          bytes: text.bytesize,
          omitted_bytes: text.bytesize - max_bytes
        }
      end

      def head_tail(text, bytes: HEAD_TAIL_BYTES)
        text = text.to_s
        return { head: text, tail: "", truncated: false, bytes: text.bytesize } if text.bytesize <= bytes * 2

        {
          head: safe_byteslice(text, 0, bytes),
          tail: safe_byteslice(text, -bytes, bytes),
          truncated: true,
          bytes: text.bytesize,
          omitted_bytes: text.bytesize - (bytes * 2)
        }
      end

      def proposal_payload(proposal)
        dependencies = proposal.dependencies.sort_by(&:slug)
        {
          slug: proposal.slug,
          title: proposal.title,
          body: proposal.body,
          kind: proposal.kind,
          state: proposal.state,
          labels: labels_for(proposal),
          dependencies: dependencies.map(&:slug),
          depends_on_epic_ids: proposal.epic_prerequisite_ids,
          depends_on_job_ids: Array(proposal.depends_on_job_ids),
          insertion: proposal.insertion_json,
          dependency_requirements: ProposalJobDependencyRequirements.for_proposal(proposal, dependencies: dependencies),
          route_to_backlog: proposal.route_to_backlog?,
          initial_job_state: proposal.route_to_backlog? ? "backlog" : "default",
          investigation: proposal.investigation?,
          provider_setting: proposal.provider_setting,
          priority: proposal.priority,
          question_eagerness: proposal.question_eagerness,
          question_eagerness_reason: proposal.question_eagerness_reason,
          planned_execution: proposal.planned_execution_json,
          depends_on_proposal_slugs: proposal.epic_dependency_slugs,
          repository_id: proposal.effective_repository&.id,
          repository: proposal.effective_repository&.slug,
          goal_provenance: App::GoalProvenancePayload.for(proposal),
          proposer: App::ChatMessagePayload.proposer_json(proposal),
          target_epic: target_epic_payload(proposal),
          materialized: materialized_payload(proposal)
        }
      end

      def materialized_payload(proposal)
        return { kind: "rejected", reason: proposal.state } if proposal.rejected? || proposal.withdrawn?

        case proposal.materialized_record
        when Job
          {
            kind: "job",
            job_id: proposal.job.id,
            job_title: proposal.job.issue_title,
            job_state: proposal.job.state
          }
        when Epic
          {
            kind: "epic",
            epic_id: proposal.epic.id,
            epic_title: proposal.epic.title,
            child_jobs: proposal.child_proposals.confirmed.includes(:job).map do |child|
              { job_id: child.job_id, title: child.job&.issue_title }
            end
          }
        end
      end

      def target_epic_payload(proposal)
        return unless proposal.target_epic

        { id: proposal.target_epic.id, number: proposal.target_epic.number, label: proposal.target_epic.slug }
      end

      def labels_for(proposal)
        raw = proposal.labels
        return [] if raw.blank?
        return raw if raw.is_a?(Array)

        JSON.parse(raw)
      rescue JSON::ParserError
        Array(raw)
      end

      def broadcast_proposal_created(chat_session, proposal)
        payload = {
          action: "update_proposal",
          proposal_id: proposal.id
        }
        if App::ChatMessagePayload.job_status_pending_proposal_kind?(proposal)
          payload[:job_status_proposal] = App::ChatMessagePayload.job_status_proposal_json(proposal)
        end
        AppEvents.broadcast(
          user: chat_session.user,
          type: "updated",
          resource: "chat",
          id: chat_session.id,
          changed: [ "proposal" ],
          payload: payload
        )
      end

      def safe_byteslice(text, start, length)
        text.to_s.safe_byteslice(start, length)
      end
    end
  end
end
