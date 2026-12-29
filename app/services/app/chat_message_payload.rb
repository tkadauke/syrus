module App
  class ChatMessagePayload
    MAX_TOOL_CONTENT_BYTES = 16.kilobytes
    MAX_SHELL_OUTPUT_BYTES = 8.kilobytes
    TRUNCATION_MARKER = "\n… truncated …".freeze
    include Rails.application.routes.url_helpers

    def self.messages(messages, repository:)
      new(repository: repository).messages(messages)
    end

    def self.full_content(content)
      content.is_a?(Hash) ? content.except("text", "attachments") : content
    end

    def self.proposal(proposal, chat_session:, repository:)
      new(repository: repository).send(:proposal_json, proposal, chat_session: chat_session)
    end

    def self.proposal_title(proposal)
      proposal.title
    end

    def self.proposer_json(proposal)
      App::ProposerPayload.for(proposal)
    end

    def self.anchor_message_id(proposal)
      if proposal.message_anchors.loaded?
        proposal.message_anchors.max_by(&:id)&.id
      else
        proposal.message_anchors.reorder(id: :desc).pick(:id)
      end
    end

    JOB_STATUS_PENDING_PROPOSAL_KINDS = %w[job syrus_issue epic].freeze

    def self.job_status_pending_proposal_kind?(proposal)
      JOB_STATUS_PENDING_PROPOSAL_KINDS.include?(proposal.kind) && proposal.parent_proposal_id.nil?
    end

    # Shared shape for a proposal card on the chat Jobs tab's "Proposed"
    # section -- used both by the initial ChatJobStatusQuery fetch and by the
    # proposal AppEvents broadcasts, so a live add/remove patch on the
    # frontend never needs a refetch to have enough data to render or link
    # the card.
    def self.job_status_proposal_json(proposal)
      {
        id: proposal.id,
        kind: proposal.kind,
        title: proposal_title(proposal),
        state: proposal.state,
        anchor_message_id: anchor_message_id(proposal),
        dependency_ids: proposal.dependency_edges.map(&:depends_on_id),
        active_children_count: proposal.epic? ? proposal.active_child_proposals.count : nil,
        created_at: proposal.created_at&.iso8601
      }
    end

    def initialize(repository:)
      @repository = repository
      @proposal_by_chat_and_slug = {}
      @jobs_by_user_and_id = {}
      @epics_by_user_and_id = {}
      @documents_by_id = {}
      @repositories_by_user_and_id = {}
      @chat_shell_commands_by_id = {}
      @bridge_threads_by_id = {}
      @chat_titles_by_id = {}
      @pending_action_outcomes = {}
      @scoped_event_presentations = {}
    end

    def messages(messages)
      records = messages.to_a
      ChatAttachmentRef.preload(records)
      preload_message_associations(records)
      preload_legacy_mention_participants(records)
      preload_participant_ids(records)
      preload_pending_action_outcomes(records)
      preload_mentionables(records)
      preload_chat_shell_commands(records)
      preload_cross_chat_bridges(records)
      preload_scoped_event_presentations(records)
      payloads = records.map { |message| message_json(message) }
      payloads = ChatPayloadContributions.message_payload(messages: records, payloads: payloads)
      presentations = ChatIdentityContributions.message_presentations(messages: records)
      payloads.zip(records).map do |payload, message|
        payload.merge(presentations.fetch(message.id, {}).symbolize_keys)
      end
    end

    private

    def preload_message_associations(messages)
      return if messages.blank?

      # Callers often hold messages created before a pending action completed.
      # Reload the association graph so terminal payloads never serialize the
      # stale in-memory action/group state from creation time.
      messages.each do |message|
        association = message.association(:pending_action)
        next unless association.loaded?

        association.target&.pending_action_group&.association(:chat_pending_actions)&.reset
        association.reset
      end

      ActiveRecord::Associations::Preloader.new(
        records: messages,
        associations: [
          :chat_session,
          { pending_action: { pending_action_group: :chat_pending_actions } },
          :sender_user
        ]
      ).call
      proposal_messages = messages.select(&:proposal_id)
      return if proposal_messages.empty?

      ActiveRecord::Associations::Preloader.new(
        records: proposal_messages,
        associations: {
          proposal: [
            :chat_session,
            :repository,
            :job,
            :epic,
            :target_epic,
            :proposer,
            :message_anchors,
            { dependencies: [ :chat_session, :repository, :job, :epic, :message_anchors ] },
            { child_proposals: [
              :chat_session,
              :repository,
              :job,
              :epic,
              :proposer,
              :message_anchors,
              { dependencies: [ :chat_session, :repository, :job, :epic, :message_anchors ] }
            ] }
          ]
        }
      ).call
    end

    def preload_participant_ids(messages)
      chat_ids = messages.map(&:chat_session_id).uniq
      @participant_ids_by_chat = ChatParticipant.where(chat_session_id: chat_ids).pluck(:chat_session_id, :user_id)
        .group_by(&:first).transform_values { |pairs| pairs.map(&:last).to_set }
    end

    def preload_legacy_mention_participants(messages)
      sessions = messages.select { |message| message.role == "user" && message.mentions.nil? }.map(&:chat_session).uniq
      return if sessions.empty?

      ActiveRecord::Associations::Preloader.new(
        records: sessions,
        associations: { chat_participants: { user: :handle_record } }
      ).call
    end

    def preload_mentionables(messages)
      human_ids = messages.flat_map(&:resolved_mentions).filter_map do |mention|
        mention["id"] if mention["kind"] == "human"
      end.map(&:to_i).uniq
      loaded_users = messages.filter_map do |message|
        association = message.chat_session.association(:chat_participants)
        association.target.map(&:user) if association.loaded?
      end.flatten.index_by(&:id)
      remaining_ids = human_ids - loaded_users.keys
      users = loaded_users.values + User.where(id: remaining_ids).includes(:handle_record).to_a
      @mentionables_by_key = users.index_by do |user|
        [ "human", user.id.to_s ]
      end
      @mentionables_by_key[[ "syrus", "syrus" ]] = Mentionables::Syrus.new
    end

    def preload_pending_action_outcomes(messages)
      actions = messages.filter_map(&:pending_action).uniq
      @pending_action_outcomes = actions.group_by do |action|
        PendingActions.for(action.action.presence || action.action_type)
      end.flat_map do |presenter_class, grouped_actions|
        presenter_class.preload_tool_card_outcomes(grouped_actions).to_a
      end.to_h
    end

    def preload_chat_shell_commands(messages)
      ids = messages.filter_map { |message| message.content["chat_shell_command_id"] if message.content.is_a?(Hash) }.map(&:to_i).uniq
      return if ids.empty?

      @chat_shell_commands_by_id = ChatShellCommand.where(id: ids).index_by(&:id)
    end

    # Cross-chat bridge messages (ChatSession::CrossChatMessage's outbound and
    # closure-notice writes, plus ChatSession::WakeupTurn's inbound write) have
    # no dedicated FK -- the thread id and counterpart chat id live entirely in
    # the free-form `content` JSON. Batch-resolve both here so message_json can
    # attach a display-only `cross_chat_bridge` block (thread id, direction,
    # counterpart chat id + title) without a query per message.
    def preload_cross_chat_bridges(messages)
      bridge_messages = messages.select { |message| bridge_thread_id(message) }
      return if bridge_messages.empty?

      thread_ids = bridge_messages.filter_map { |message| bridge_thread_id(message) if closure_notice?(message) }.uniq
      @bridge_threads_by_id = thread_ids.any? ? ChatBridgeThread.where(id: thread_ids).index_by(&:id) : {}

      counterpart_ids = bridge_messages.filter_map { |message| counterpart_chat_session_id(message) }.uniq
      @chat_titles_by_id = counterpart_ids.any? ? ChatSession.where(id: counterpart_ids).pluck(:id, :title).to_h : {}
    end

    def message_json(message)
      addressable = lambda do |mentionable, chat_session|
        mentionable.kind != "human" || @participant_ids_by_chat.fetch(chat_session.id, Set.new).include?(mentionable.id)
      end
      text, mentions = message.rendered_text_and_mentions(addressable: addressable) do |kind, id|
        key = [ kind.to_s, id.to_s ]
        @mentionables_by_key.fetch(key) do
          @mentionables_by_key[key] = Mentionables::Resolver.find(kind: kind, id: id)
        end
      end
      payload = {
        type: "message",
        id: message.id,
        entity_revision: message.entity_revision,
        role: message.role,
        tool_name: message.tool_name,
        content: payload_content(message),
        text: text,
        mentions: mentions,
        bookmarkable: message.bookmarkable?,
        sender_user: sender_user_json(message),
        pinnable: message.pinnable?,
        created_at: message.created_at.iso8601
      }
      payload[:client_idempotency_key] = message.client_idempotency_key if message.client_idempotency_key.present?

      if message.content.is_a?(Hash) && message.content["attachments"].is_a?(Array)
        payload[:attachments] = ChatAttachmentRef.for(message).map(&:payload)
      end
      payload[:video_walkthrough_id] = message.content["video_walkthrough_id"] if message.content.is_a?(Hash) && message.content["video_walkthrough_id"].present?
      if message.content.is_a?(Hash) && message.content["chat_shell_command_id"].present?
        shell_command_payload = chat_shell_command_json(message)
        payload[:chat_shell_command] = shell_command_payload if shell_command_payload
      end
      payload[:sidechain] = true if message.sidechain
      payload[:parent_tool_use_id] = message.parent_tool_use_id if message.parent_tool_use_id.present?
      payload[:proposal] = proposal_json(message.proposal, chat_session: message.chat_session) if message.proposal_id.present?
      if message.pending_action_id.present?
        payload[:pending_action] = pending_action_json(message.pending_action, chat_session: message.chat_session)
        if payload[:pending_action].nil?
          payload[:pending_action_retired] = true
          payload[:pending_action_retirement_hides_message] = message.role.in?(%w[tool_use tool_result])
        end
      end
      bridge = cross_chat_bridge_json(message)
      payload[:cross_chat_bridge] = bridge if bridge
      payload[:scoped_event_turn] = @scoped_event_presentations[message.chat_scoped_event_id] if message.chat_scoped_event_id

      payload
    end

    def preload_scoped_event_presentations(messages)
      event_ids = messages.filter_map(&:chat_scoped_event_id).uniq
      return if event_ids.empty?

      events = ChatScopedEvent.where(id: event_ids).includes(:job, :epic).index_by(&:id)
      @scoped_event_presentations = events.transform_values { |event| scoped_event_presentation(event) }
    end

    def scoped_event_presentation(event)
      subject = if event.job
        { kind: "job", id: event.job_id, label: event.job.slug, path: "/jobs/#{event.job_id}" }
      elsif event.epic
        { kind: "epic", id: event.epic_id, label: event.epic.slug, path: "/epics/#{event.epic_id}" }
      elsif event.payload["workflow_id"].present?
        workflow_id = event.payload["workflow_id"].to_i
        job_id = event.payload["job_id"].presence
        path = job_id ? "/jobs/#{job_id}?tab=workflows#workflow-#{workflow_id}" : "/admin/workflows/#{workflow_id}"
        workflow_label = "WF-#{workflow_id}"
        { kind: "workflow", id: workflow_id, label: workflow_label, path: path }
      end
      {
        id: event.id,
        disposition: event.delivery_state.in?(%w[pending enqueued]) ? "active" : event.delivery_state,
        dismissal_reason: event.dismissal_reason,
        subject: subject,
        created_at: event.created_at&.iso8601,
        dismissed_at: event.dismissed_at&.iso8601
      }
    end

    def payload_content(message)
      content = message.content
      return content unless content.is_a?(Hash)

      content = self.class.full_content(content)
      return content unless %w[tool_use tool_result].include?(message.role)
      return content if content.to_json.bytesize <= MAX_TOOL_CONTENT_BYTES

      content.slice("type", "id", "name", "tool_use_id", "is_error", "benign_cleanup").merge(
        "truncated" => true,
        "content_path" => "/api/v1/app/chats/#{message.chat_session_id}/messages/#{message.id}/content"
      )
    end

    def sender_user_json(message)
      return nil unless message.role == "user"

      sender = message.sender_user
      return nil unless sender

      { id: sender.id, name: sender.display_name }
    end

    def chat_shell_command_json(message)
      shell_command = @chat_shell_commands_by_id[message.content["chat_shell_command_id"].to_i]
      return nil unless shell_command

      payload = {
        id: shell_command.id,
        command: shell_command.command,
        output: shell_command.running? ? nil : truncated_shell_output(shell_command.output),
        outcome: shell_command.outcome,
        exit_status: shell_command.exit_status,
        started_at: shell_command.started_at&.iso8601,
        finished_at: shell_command.finished_at&.iso8601
      }
      if !shell_command.running? && shell_command.output.to_s.bytesize > MAX_SHELL_OUTPUT_BYTES
        payload[:output_truncated] = true
        payload[:output_path] = "/api/v1/app/chats/#{message.chat_session_id}/messages/#{message.id}/content"
      end
      payload
    end

    def truncated_shell_output(output)
      return output if output.to_s.bytesize <= MAX_SHELL_OUTPUT_BYTES

      output.to_s.safe_byteslice(0, MAX_SHELL_OUTPUT_BYTES) + TRUNCATION_MARKER
    end

    def bridge_thread_id(message)
      return nil unless message.content.is_a?(Hash)

      message.content["bridge_thread_id"] || message.content["thread_id"]
    end

    # An outbound message and the inbound wakeup-delivered message both carry
    # their own counterpart id directly; only the hop-limit closure notice
    # (posted identically to both sides of the thread) needs the thread record
    # to work out which side is "the other chat" relative to this message.
    def closure_notice?(message)
      content = message.content
      content.is_a?(Hash) && content["cross_chat_bridge"] != "outbound" && content["requested_by"] != "cross_chat"
    end

    def counterpart_chat_session_id(message)
      content = message.content
      return content["target_chat_session_id"] if content["cross_chat_bridge"] == "outbound"
      return content["origin_chat_session_id"] if content["requested_by"] == "cross_chat"

      thread = @bridge_threads_by_id[bridge_thread_id(message)]
      return nil unless thread

      thread.origin_chat_session_id == message.chat_session_id ? thread.target_chat_session_id : thread.origin_chat_session_id
    end

    def cross_chat_bridge_json(message)
      thread_id = bridge_thread_id(message)
      return nil unless thread_id

      counterpart_id = counterpart_chat_session_id(message)
      return nil unless counterpart_id

      direction = if message.content["cross_chat_bridge"] == "outbound"
        "outbound"
      elsif message.content["requested_by"] == "cross_chat"
        "inbound"
      else
        "closed"
      end

      {
        thread_id: thread_id,
        direction: direction,
        counterpart_chat_session_id: counterpart_id,
        counterpart_chat_title: @chat_titles_by_id[counterpart_id]
      }
    end

    def pending_action_json(action, chat_session:)
      return nil unless action&.visible_in_chat_payload?

      if ChatPendingAction::TERMINAL_REQUEST_STATES.include?(action.state)
        terminal = {
          id: action.id,
          state: action.state,
          label: pending_action_label(action)
        }
        presenter_class = PendingActions.for(action.action.presence || action.action_type)
        terminal[:outcome] = @pending_action_outcomes[action.id] if presenter_class.include_terminal_tool_card_outcome? && @pending_action_outcomes[action.id].present?
        return terminal
      end

      pending_action_detail_json(action, chat_session: chat_session)
    end

    def pending_action_detail_json(action, chat_session:)
      payload = action.payload || {}
      base = {
        id: action.id,
        action: action.action.presence || action.action_type,
        state: action.state,
        label: pending_action_label(action),
        detail: pending_action_detail(action),
        execution_status: action.execution_status,
        execution_step: action.execution_step,
        execution_error: action.execution_error,
        app_confirm_path: "/api/v1/app/chats/#{chat_session.id}/pending_actions/#{action.id}/confirm",
        app_reject_path: "/api/v1/app/chats/#{chat_session.id}/pending_actions/#{action.id}/reject",
        app_cancel_path: "/api/v1/app/chats/#{chat_session.id}/pending_actions/#{action.id}"
      }
      if action.action == "create_coworker" && action.pending?
        base[:app_update_path] = "/api/v1/app/chats/#{chat_session.id}/pending_actions/#{action.id}"
      end
      base[:reason] = action.reason if action.reason.present?
      presenter = PendingActions.for(action.action.presence || action.action_type).new(action)
      base.merge!(cached_pending_action_presentation(action, presenter))
      outcome = @pending_action_outcomes[action.id]
      outcome ||= presenter.tool_card_outcome if presenter.respond_to?(:tool_card_outcome)
      if outcome.present?
        base[:outcome] = outcome
      end

      presenter_resource = ::App::Presentation.pending_action_resource(action)
      return base.merge(presenter_resource) if presenter_resource

      case action.action.presence || action.action_type
      when *ChatPendingAction::JOB_RESOURCE_ACTIONS
        if (job = cached_action_job(action, payload["job_id"]))
          base.merge(resource_title: job.issue_title, resource_url: job_path(job))
        else
          base
        end
      when *ChatPendingAction::EPIC_RESOURCE_ACTIONS
        if (epic = cached_action_epic(action, payload["epic_id"]))
          base.merge(resource_title: epic.title, resource_url: epic_path(epic))
        else
          base
        end
      when "create_repo_document", "delete_repo_document"
        if (document = pending_action_document(action, payload))
          base.merge(repository_document_resource(document))
        else
          base
        end
      when "delete_design_doc"
        title = payload["title"].presence || payload["doc_ref"].presence
        url = payload["design_doc_id"].present? ? "/design_docs/#{payload["design_doc_id"]}" : nil
        title ? base.merge(resource_title: title, resource_url: url) : base
      when "reopen_epic_and_attach_job"
        if (epic = cached_repository_epic(action.repository, payload["epic_id"]))
          base.merge(resource_title: epic.title, resource_url: epic_path(epic))
        else
          base
        end
      when "submit_coding_changes"
        if (repo = cached_user_repository(action.user, payload["repository_id"]))
          base.merge(resource_title: repo.slug, resource_url: repository_path(repo))
        else
          base
        end
      else
        base
      end
    end

    def cached_pending_action_presentation(action, presenter)
      fingerprint = Digest::SHA256.hexdigest(action.attributes.slice("action", "action_type", "payload", "before_snapshot", "after_snapshot").to_json)
      Rails.cache.fetch([ "chat-pending-action-message-presentation", action.cache_key_with_version, Current.user&.id, fingerprint ]) do
        {
          before_snapshot: action.before_snapshot.presence,
          after_snapshot: action.after_snapshot.presence,
          review: presenter.tool_card_review.presence
        }.compact
      end
    end

    def proposal_json(proposal, chat_session:)
      return nil unless proposal

      materialized = proposal.materialized_record
      materialized_epic = materialized.is_a?(Epic) ? materialized : nil
      scoped_repository = proposal.effective_repository || @repository
      epic_dependency_tokens = proposal.epic_dependency_tokens
      dependency_records = ordered_dependencies(proposal).reject { |dependency| epic_dependency_tokens.include?(dependency.slug) }
      epic_dependency_records = epic_dependency_json(proposal)
      job_id_dependency_records = job_id_dependency_json(proposal)
      epic_id_dependency_records = epic_id_dependency_json(proposal)
      visible_dependencies = unique_visible_dependencies(
        dependency_records.map { |dependency| dependency_json(dependency) } +
          epic_dependency_records +
          job_id_dependency_records +
          epic_id_dependency_records
      )
      dependency_slugs = dependency_records.map(&:slug) + epic_dependency_tokens
      base = {
        id: proposal.id,
        kind: proposal.kind,
        kind_label: proposal.kind.to_s.humanize,
        state: proposal.state,
        state_label: proposal.state.humanize,
        title: proposal.title,
        slug: proposal.slug,
        body: proposal.body,
        proposed: proposal.proposed?,
        resolved: proposal.resolved?,
        epic_bundle: proposal.epic_bundle?,
        scoped_repository_slug: scoped_repository&.slug,
        dependency_slugs: dependency_slugs,
        depends_on_job_ids: proposal.depends_on_job_ids || [],
        insertion: proposal.insertion_json,
        dependency_requirements: ProposalJobDependencyRequirements.for_proposal(proposal, dependencies: dependency_records),
        depends_on_epic_ids: proposal.depends_on_epic_ids || [],
        dependencies: visible_dependencies,
        has_dependencies: visible_dependencies.any?,
        target_epic_id: proposal.target_epic_id,
        target_epic_label: proposal.target_epic&.slug,
        route_to_backlog: proposal.route_to_backlog?,
        route_label: proposal.route_to_backlog? ? "Backlog" : "Start normally",
        investigation: proposal.investigation?,
        provider_setting: proposal.try(:provider_setting) || Job::ProviderSetting::Base::DEFAULT_VALUE,
        priority: proposal.priority,
        planned_execution: proposal.planned_execution_json,
        goal_provenance: App::GoalProvenancePayload.for(proposal),
        proposer: self.class.proposer_json(proposal),
        app_update_path: "/api/v1/app/chats/#{chat_session.id}/proposals/#{proposal.id}",
        app_confirm_path: "/api/v1/app/chats/#{chat_session.id}/proposals/#{proposal.id}/confirm",
        app_reject_path: "/api/v1/app/chats/#{chat_session.id}/proposals/#{proposal.id}/reject",
        materialized_label: proposal.materialized_label,
        materialized_path: materialized_path(materialized),
        materialized: materialized_json(proposal),
        # When the proposal became an Epic, expose its state + state-change path
        # so the chat can offer a "Start" (move to In Progress) action.
        materialized_epic_state: materialized_epic&.state,
        materialized_epic_state_path: materialized_epic ? "/api/v1/app/epics/#{materialized_epic.id}/state" : nil,
        media_ids: proposal.media_ids || []
      }
      base.except!(:kind_label, :state_label, :route_label, :app_update_path, :app_confirm_path, :app_reject_path, :materialized_label, :materialized_path)

      if proposal.resolved?
        base.delete(:body)
        base[:body_path] = "/api/v1/app/chats/#{chat_session.id}/proposals/#{proposal.id}"
      end

      if proposal.epic_bundle?
        child_proposals = ordered_child_proposals(proposal)
        active_children = child_proposals.reject(&:rejected?)
        base.merge(
          active_children_count: active_children.size,
          children: child_proposals.map { |child| child_proposal_json(child, chat_session: chat_session) }
        )
      else
        base
      end
    end

    def dependency_json(proposal)
      {
        slug: proposal.slug,
        title: proposal.title,
        state: proposal.state,
        confirmed: proposal.confirmed?,
        anchor_message_id: anchor_message_id(proposal),
        materialized_label: proposal.materialized_label,
        materialized_path: materialized_path(proposal.materialized_record)
      }
    end

    def epic_dependency_json(proposal)
      proposal.epic_dependency_tokens.filter_map do |token|
        if token.match?(/\Aepic:\d+\z/)
          epic = cached_user_epics(proposal.chat_session.user, [ token.split(":", 2).last.to_i ])[token.split(":", 2).last.to_i]
          next unless epic

          {
            slug: token,
            title: epic.slug,
            display_label: epic.slug,
            state: epic.state,
            confirmed: true,
            anchor_message_id: nil,
            materialized_path: epic_path(epic)
          }
        else
          dependency = proposal_for_slug(proposal.chat_session, token)
          if dependency&.confirmed? && dependency.epic
            {
              slug: token,
              title: dependency.epic.slug,
              display_label: dependency.epic.slug,
              state: dependency.epic.state,
              confirmed: true,
              anchor_message_id: anchor_message_id(dependency),
              materialized_path: epic_path(dependency.epic)
            }
          else
            {
              slug: token,
              title: token,
              display_label: token,
              state: dependency&.state || "unresolved",
              confirmed: false,
              anchor_message_id: dependency ? anchor_message_id(dependency) : nil,
              materialized_path: nil
            }
          end
        end
      end
    end

    def job_id_dependency_json(proposal)
      job_ids = proposal.depends_on_job_ids.presence
      return [] if job_ids.blank?

      job_records = cached_user_jobs(proposal.chat_session.user, job_ids)
      job_ids.filter_map { |id| job_records[id] }.map do |job|
        {
          slug: job.slug,
          title: job.title,
          state: job.state,
          confirmed: true,
          anchor_message_id: nil,
          materialized_label: job.slug,
          materialized_path: job_path(job)
        }
      end
    end

    def epic_id_dependency_json(proposal)
      epic_ids = proposal.depends_on_epic_ids.presence
      return [] if epic_ids.blank?

      epic_records = cached_user_epics(proposal.chat_session.user, epic_ids)
      epic_ids.filter_map { |id| epic_records[id] }.map do |epic|
        {
          slug: "epic:#{epic.id}",
          title: epic.slug,
          display_label: epic.slug,
          state: epic.state,
          confirmed: true,
          anchor_message_id: nil,
          materialized_path: epic_path(epic)
        }
      end
    end

    def unique_visible_dependencies(dependencies)
      seen = {}
      selected = []

      dependencies.each do |dependency|
        identities = visible_dependency_identities(dependency)
        if identities.empty?
          selected << dependency
          next
        end

        index = identities.filter_map { |identity| seen[identity] }.first
        if index
          selected[index] = preferred_visible_dependency(selected[index], dependency)
        else
          index = selected.length
          selected << dependency
        end

        identities.each { |identity| seen[identity] = index }
        visible_dependency_identities(selected[index]).each { |identity| seen[identity] = index }
      end

      selected
    end

    def visible_dependency_identities(dependency)
      identities = []
      path = dependency[:materialized_path].presence
      identities << "path:#{path}" if path

      label = [
        dependency[:display_label],
        dependency[:materialized_label],
        dependency[:title],
        dependency[:slug]
      ].find(&:present?)
      identities << "label:#{label.upcase}" if label.to_s.match?(/\A(?:EPIC|JOB)-\d+\z/i)

      identities
    end

    def preferred_visible_dependency(current, candidate)
      return candidate if (visible_dependency_score(candidate) <=> visible_dependency_score(current)).positive?

      current
    end

    def visible_dependency_score(dependency)
      [
        dependency[:materialized_path].present? ? 1 : 0,
        dependency[:confirmed] ? 1 : 0,
        dependency[:anchor_message_id].present? ? 1 : 0
      ]
    end

    def child_proposal_json(proposal, chat_session:)
      dependency_records = ordered_dependencies(proposal)
      payload = {
        id: proposal.id,
        title: proposal.title,
        slug: proposal.slug,
        body: proposal.body,
        state: proposal.state,
        state_label: proposal.state.humanize,
        proposed: proposal.proposed?,
        repository_slug: proposal.repository&.slug || @repository&.slug,
        dependencies: dependency_records.map(&:slug),
        depends_on_job_ids: proposal.depends_on_job_ids || [],
        insertion: proposal.insertion_json,
        dependency_requirements: ProposalJobDependencyRequirements.for_proposal(proposal, dependencies: dependency_records),
        depends_on_epic_ids: proposal.depends_on_epic_ids || [],
        provider_setting: proposal.try(:provider_setting) || Job::ProviderSetting::Base::DEFAULT_VALUE,
        priority: proposal.priority,
        planned_execution: proposal.planned_execution_json,
        goal_provenance: App::GoalProvenancePayload.for(proposal),
        proposer: self.class.proposer_json(proposal),
        media_ids: proposal.media_ids || [],
        dependency_details: dependency_records.map { |dependency| child_dependency_json(proposal, dependency) },
        app_update_path: "/api/v1/app/chats/#{chat_session.id}/proposals/#{proposal.id}",
        app_reject_path: "/api/v1/app/chats/#{chat_session.id}/proposals/#{proposal.id}/reject"
      }
      payload.except!(:state_label, :app_update_path, :app_reject_path)
      if proposal.resolved?
        payload.delete(:body)
        payload[:body_path] = "/api/v1/app/chats/#{chat_session.id}/proposals/#{proposal.id}"
        payload.except!(:provider_setting, :planned_execution, :goal_provenance, :dependency_details)
      end
      payload
    end

    def child_dependency_json(proposal, dependency)
      {
        slug: dependency.slug,
        title: dependency.title,
        scope: dependency.parent_proposal_id == proposal.parent_proposal_id ? "sibling" : "cross_card",
        confirmed: dependency.confirmed?,
        materialized_label: dependency.materialized_label,
        materialized_path: materialized_path(dependency.materialized_record)
      }
    end

    def text_from_content(message)
      content = message.content
      if content.is_a?(Array)
        # Canonical format: content-blocks array — extract text blocks only
        content.filter_map { |b| b["text"] if b.is_a?(Hash) && b["type"] == "text" }.join
      elsif content.is_a?(Hash)
        content["text"].to_s
      else
        content.to_s
      end
    end

    def materialized_path(record)
      case record
      when Job then job_path(record)
      when Epic then epic_path(record)
      end
    end

    def ordered_dependencies(proposal)
      records = proposal.dependencies.loaded? ? proposal.dependencies.to_a : proposal.dependencies.includes(:job, :epic, :message_anchors).to_a
      records.sort_by(&:slug)
    end

    def ordered_child_proposals(proposal)
      records = proposal.child_proposals.loaded? ? proposal.child_proposals.to_a : proposal.child_proposals.includes(:repository, :job, :epic, :message_anchors, dependencies: [ :job, :epic, :message_anchors ]).to_a
      records.sort_by { |child| [ child.child_position || 0, child.created_at || Time.at(0), child.id || 0 ] }
    end

    def anchor_message_id(proposal)
      self.class.anchor_message_id(proposal)
    end

    def proposal_for_slug(chat_session, slug)
      key = [ chat_session.id, slug.to_s ]
      @proposal_by_chat_and_slug.fetch(key) do
        scope = chat_session.proposals
        proposal = if scope.loaded?
          scope.detect { |candidate| candidate.slug == slug }
        else
          scope.includes(:epic, :message_anchors).find_by(slug: slug)
        end
        @proposal_by_chat_and_slug[key] = proposal
      end
    end

    def cached_user_jobs(user, ids)
      cache = @jobs_by_user_and_id[user.id] ||= {}
      missing_ids = ids.map(&:to_i).uniq - cache.keys
      if missing_ids.any?
        cache.merge!(Job.visible_to(user, scope: user.jobs).where(id: missing_ids).index_by(&:id))
      end
      cache
    end

    def cached_user_epics(user, ids = nil)
      cache = @epics_by_user_and_id[user.id] ||= {}
      missing_ids = Array(ids).map(&:to_i).uniq - cache.keys
      cache.merge!(user.epics.where(id: missing_ids).index_by(&:id)) if missing_ids.any?
      cache
    end

    def cached_action_job(action, id)
      id = id.to_i
      return if id <= 0

      if action.user.admin?
        @admin_jobs_by_id ||= {}
        @admin_jobs_by_id[id] ||= Job.visible_to(action.user, scope: Job.all).find_by(id: id)
      else
        cached_user_jobs(action.user, [ id ])[id]
      end
    end

    def cached_action_epic(action, id)
      id = id.to_i
      return if id <= 0

      if action.user.admin?
        @admin_epics_by_id ||= {}
        @admin_epics_by_id[id] ||= Epic.find_by(id: id)
      else
        cached_user_epics(action.user, [ id ])[id]
      end
    end

    def cached_document(id)
      id = id.to_i
      return if id <= 0

      @documents_by_id[id] ||= Document.find_by(id: id)
    end

    def pending_action_document(action, payload)
      return action.result if action.action == "create_repo_document" && action.result.is_a?(Document)

      cached_document(payload["document_id"])
    end

    def repository_document_resource(document)
      repository = document.repository
      url = "/api/v1/app/repository_documents/#{document.id}/file"

      {
        resource_title: document.title,
        resource_url: url,
        document: {
          id: document.id,
          title: document.title,
          repository_id: repository&.id,
          repository_slug: repository&.slug,
          content_type: document.content_type,
          size_bytes: document.byte_size,
          url: url
        }
      }
    end

    def cached_repository_epic(repository, id)
      id = id.to_i
      return if id <= 0 || !repository

      cached_user_epics(repository.user, [ id ])[id]&.then { |epic| epic.repository_id == repository.id ? epic : nil }
    end

    def cached_user_repository(user, id)
      id = id.to_i
      return if id <= 0

      cache = @repositories_by_user_and_id[user.id] ||= {}
      cache[id] ||= user.repositories.active.find_by(id: id)
    end

    def pending_action_label(action)
      ::App::Presentation.pending_action_label(action)
    end

    def pending_action_detail(action)
      ::App::Presentation.pending_action_detail(action)
    end

    def materialized_json(proposal)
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
  end
end
