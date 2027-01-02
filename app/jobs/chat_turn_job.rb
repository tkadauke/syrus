require "base64"
require "fileutils"
require "net/http"
require "open3"
require "securerandom"
require "tempfile"
require "tmpdir"

class ChatTurnJob < ApplicationJob
  CONCURRENCY_GROUP = "repository_chat"
  STOP_REQUEST_POLL_INTERVAL = 1.second

  queue_as :chat
  discard_on StandardError

  limits_concurrency to: 1, group: CONCURRENCY_GROUP, key: ->(chat_session_id, *) {
    "chat:#{chat_session_id}"
  }, duration: 30.minutes

  class << self
    attr_accessor :agent_runner

    def claude_file_flag_supported?
      return @claude_file_flag_supported unless @claude_file_flag_supported.nil?

      capture = ProcessRunner.new(
        env: {}, command: [ "claude", "--help" ], mounts: ProcessRunner.probe_mounts,
        network: "grader", timeout: 10, kind: "runtime_probe"
      ).capture
      @claude_file_flag_supported = capture.success? && "#{capture.stdout}#{capture.stderr}".match?(/--file\b/)
    rescue StandardError
      @claude_file_flag_supported = false
    end
  end

  SIDECAR_ENV_FORWARD = AgentProviders::Base::SIDECAR_ENV_FORWARD

  def perform(chat_session_id, user_message_id)
    turn_started = false
    chat = ChatSession.includes(
      :user,
      :attached_repositories,
      :attached_jobs,
      :attached_repository_documents,
      attached_epics: [ :repository, { jobs: :repository } ]
    ).find(chat_session_id)
    return if chat.archived_turn?(user_message_id)
    # The external MCP client is this chat's agent. A card outcome or an
    # operator message here is for that client to read, not a turn for
    # Syrus's own chat agent to take.
    return if chat.mcp_bridge?

    user_message = chat.messages.find(user_message_id)
    lifecycle = ChatTurnLifecycles.for(chat_session: chat, user_message: user_message)
    admission = lifecycle.admission.to_h
    if admission[:queue].present?
      self.class.set(queue: admission.fetch(:queue)).perform_later(chat_session_id, user_message_id)
      return
    end
    unless Thread.current[:syrus_chat_turn_lifecycle_locked]
      return lifecycle.synchronize do
        Thread.current[:syrus_chat_turn_lifecycle_locked] = true
        perform(chat_session_id, user_message_id)
      ensure
        Thread.current[:syrus_chat_turn_lifecycle_locked] = nil
      end
    end
    return unless chat.begin_turn_for!(user_message, job_id: job_id)
    turn_started = true

    @chat = chat
    @user_message = user_message
    @scoped_event = scoped_event_for(user_message)
    @user_message.update!(chat_scoped_event: @scoped_event) if @scoped_event && @user_message.chat_scoped_event_id != @scoped_event.id
    @turn_lifecycle = lifecycle
    @agent_chat = lifecycle.context
    @turn_started_at = Time.current
    lifecycle.turn_started! if lifecycle.respond_to?(:turn_started!)
    @stop_request_cutoff_at = @user_message.created_at || @turn_started_at
    @cancelled = false
    if admission[:outcome].present?
      create_message!("system", {
        text: admission.fetch(:message),
        agent_outcome: admission.fetch(:outcome)
      })
      touch_chat!
      return
    end
    # Claim the turn for this specific message before any MCP token is minted,
    # so the sidecar can tell "this turn is still running" from "a later turn
    # superseded it" without guessing from the message log.
    Thread.current[:syrus_current_chat_session] = @chat

    clear_stale_stop_request!
    @chat.clear_suggested_next_step!
    return if stop_requested?(force: true)
    @current_assistant_content = []
    @mcp_ready_server_names = Set.new
    @first_assistant_message_recorded = false

    provider = chat_provider

    if provider.credentials_missing?
      create_message!("system", text: provider.credentials_missing_message)
      touch_chat!
      return
    end

    @skill_invocation = resolve_skill_invocation
    if @skill_invocation && @skill_invocation.status != :ready
      create_message!("system", {
        text: @skill_invocation.message,
        skill_invocation: { status: @skill_invocation.status.to_s }
      })
      touch_chat!
      return
    end
    record_skill_provenance!(@skill_invocation.resolution) if @skill_invocation

    return if stop_requested?(force: true)

    workspace_path = ensure_workspace!
    parent_session_id = resume_session_id_for(provider)
    ChatContextCompactor.maybe_compact!(@chat) if Feature.chat_context_compaction_enabled?
    attachment_context = attachment_context_for(workspace_path)
    return if stop_requested?

    @chat.broadcast_controls if provider.provider == "codex"

    result = nil
    result = with_chat_mcp_config(provider) do |mcp_config|
      with_git_askpass_env do |agent_env|
        provider_with_turn_context(provider, attachment_context, agent_env.merge(cli_invocation_env(provider))).invoke(
          workspace_path: workspace_path,
          prompt: prompt_for(parent_session_id, user_text: attachment_context.fetch(:user_text)),
          log_sink: method(:record_agent_event),
          mcp_config: mcp_config,
          resume_session_id: parent_session_id,
          stop_requested: method(:stop_requested?),
          process_started: ->(process) {
            @last_stop_request_polled_at = nil
            record_mcp_startup_phase!(phase: "agent_process_spawn", provider: provider.provider, metadata: { pid: process.try(:pid) })
            @chat.broadcast_controls
          },
          **execution_workload_options
        )
      end
    end

    @turn_lifecycle.after_execution(result:) if @turn_lifecycle.respond_to?(:after_execution)

    return if stop_requested?(force: true)

    log_mcp_startup_stall!(result) if result
    flush_current_assistant_content!
    finalize_scoped_event_delivery!(result)
    return if @chat.reload.archived_turn?(@user_message.id)

    capture_session!(provider, result) if result && !ephemeral_agent_turn?
    return if @chat.reload.archived_turn?(@user_message.id)

    @chat.record_turn_usage!(result, agent_provider: provider.provider) if result
    return if @chat.reload.archived_turn?(@user_message.id)

    record_provider_success_evidence!(provider, result)
    update_coding_checkout_uncommitted_state!
    touch_chat!
    stop_requested?(force: true)
    if @chat.reload.waiting_for_permission?
      close_dangling_tool_calls!("authorization_required")
      @turn_completed_successfully = true
    elsif result&.success?
      close_dangling_tool_calls! unless @cancelled
      @turn_completed_successfully = !@cancelled
    else
      create_terminal_failure_message!(result: result, provider: provider) unless @cancelled
    end
  rescue StandardError => e
    @turn_lifecycle&.after_execution(result: result, exception: e) if @turn_lifecycle&.respond_to?(:after_execution)
    stop_requested?(force: true) || create_terminal_failure_message!(exception: e)
    touch_chat! if @chat
    fail_scoped_event_delivery!(e)
    raise
  ensure
    finalize_interrupted_scoped_event! if turn_started
    finalize_turn! if turn_started
    settle_unclaimed_turn!(chat_session_id) unless turn_started
    Thread.current[:syrus_current_chat_session] = nil
  end

  private

  # Whoever enqueued this job (WakeupTurn, the queued-message promoter, a user
  # message) set the chat's busy flag for it. A job that ends without claiming
  # the turn -- an MCP bridge chat, begin_turn_for! refusing it, or an
  # exception before the claim, which discard_on swallows -- must hand that
  # flag back, or the chat stays busy with nothing left to clear it and every
  # wakeup for it waits forever (TurnFlag.lean).
  def settle_unclaimed_turn!(chat_session_id)
    ChatSession.find_by(id: chat_session_id)&.settle_unclaimed_turn!(except_job_id: job_id)
  rescue StandardError => e
    Rails.logger.error("[ChatTurnJob] settling the busy flag of chat #{chat_session_id}: #{e.class}: #{e.message}")
  end

  # Containment is an instance-wide operator choice, not a property of which
  # kind of agent is on the other end of the chat. Asking the chat for its own
  # policy is what made "coworker" mean "mandatory container" while every other
  # chat agent ran unconfined.
  def execution_workload_options
    policy = Execution::ChatWorkloadPolicy.for_current_setting
    if @turn_lifecycle&.respond_to?(:execution_workload_policy)
      policy = @turn_lifecycle.execution_workload_policy(policy)
    end
    policy ? { workload_policy: policy } : {}
  end

  def clear_stale_stop_request!
    @chat.reload
    return unless @chat.stop_requested_at && @chat.stop_requested_at <= @stop_request_cutoff_at

    @chat.update!(stop_requested_at: nil)
  end

  def clear_stop_request_and_broadcast_controls!
    return unless @chat

    @chat.reload
    @chat.recalculate_turn_state!
    @chat.update!(stop_requested_at: nil) if @chat.stop_requested_at?
    @chat.broadcast_controls
  end

  def finalize_turn!
    return unless @chat
    if @chat.reload.archived_turn?(@user_message.id)
      @chat.end_turn_for!(@user_message) if @user_message
      return
    end

    finalize_plugin_workspace!
    ChatGoalIterationAuditor.after_turn!(
      chat_session: @chat,
      user_message: @user_message,
      termination_category: goal_turn_termination_category
    )
    finalize_plugin_turns!
    finalize_loop_turn!
    @chat.end_turn_for!(@user_message) if @user_message
    clear_stop_request_and_broadcast_controls!
    ChatQueuedMessagePromoter.deliver_one_if_idle!(@chat)
  end

  def finalize_loop_turn!
    loop_id = @user_message&.content&.[]("chat_loop_id")
    return if loop_id.blank?

    chat_loop = @chat.chat_loops.find_by(id: loop_id)
    return unless chat_loop

    chat_loop.update!(turn_in_flight: false)
    ChatLoopScheduler.schedule!(chat_loop) if chat_loop.active? && chat_loop.immediate? && !@chat.reload.archived_turn?(@user_message.id)
  end

  def goal_turn_termination_category
    return "confirmation_required" if @chat.reload.waiting_for_permission?
    return "stopped" if @cancelled || @chat.stop_requested_at?
    return "completed" if @turn_completed_successfully == true

    "provider_error"
  end

  def finalize_plugin_turns!
    Syrus::Plugin::ChatIntegration.contributions(:turn_finalizers).each do |provider|
      result = Syrus::PluginInvocation.call(
        extension_point: :chat_turn_finalizer, provider:, operation: :after_chat_turn, on_decline: nil
      ) do
          provider.after_chat_turn(
            chat_session: @chat,
            user_message: @user_message,
            turn_succeeded: @turn_completed_successfully == true
          )
      end
      if result.is_a?(Syrus::PluginInvocation::Failed)
        @chat.messages.create!(
          role: "system",
          content: { "text" => "Workspace changes are still recoverable locally, but Syrus could not save them to the coworker's home branch: #{result.message}" },
          skip_turn_trigger: true
        )
        Rails.logger.error("[ChatTurnJob] chat_turn_finalizer #{provider}: #{result.exception_class}: #{result.message}")
      end
    end
  end

  def ensure_workspace!
    workspace_path = ChatWorkspace.ensure_root!(@chat)
    if (lifecycle = plugin_workspace_lifecycle)
      prepared = Syrus::PluginInvocation.call(
        extension_point: :chat_workspace_lifecycle, provider: lifecycle, operation: :prepare,
        on_decline: workspace_path
      ) { lifecycle.prepare!(chat_session: @chat) }
      unless prepared.is_a?(Syrus::PluginInvocation::Failed)
        workspace_path = Syrus::PluginInvocation.value(prepared)
        @plugin_workspace_prepared = true
      end
    elsif coding_mode_active?
      ensure_coding_checkout!
    else
      refresh_attached_repository_checkouts!(workspace_path)
    end
    workspace_path
  end

  def plugin_workspace_lifecycle
    @plugin_workspace_lifecycle ||= Syrus::Plugin::ChatIntegration.contributions(:workspace_lifecycles).find do |provider|
      Syrus::PluginInvocation.value(Syrus::PluginInvocation.call(
        extension_point: :chat_workspace_lifecycle, provider:, operation: :applies_to, on_decline: false
      ) { provider.applies_to?(chat_session: @chat) })
    end
  end

  def finalize_plugin_workspace!
    return unless @plugin_workspace_prepared && plugin_workspace_lifecycle

    result = Syrus::PluginInvocation.call(
      extension_point: :chat_workspace_lifecycle, provider: plugin_workspace_lifecycle,
      operation: :finalize, on_decline: nil
    ) { plugin_workspace_lifecycle.finalize!(chat_session: @chat) }
    return unless result.is_a?(Syrus::PluginInvocation::Failed)

    create_message!("system", text: "The coworker workspace could not be merged: #{result.message}")
    Rails.logger.error(
      "[ChatTurnJob] plugin workspace finalization failed for chat ##{@chat.id}: " \
      "#{result.exception_class}: #{result.message}"
    )
  end

  def chat_provider
    @chat.pin_chat_provider!(broadcast: false) if active_chat.equal?(@chat) && @chat.chat_provider.blank? && @chat.messages.exists?
    ChatProviders.for(active_chat.effective_chat_provider).new(chat: active_chat, runner: self.class.agent_runner)
  end

  def record_provider_success_evidence!(provider, result)
    return unless provider.provider == "codex"
    return unless result
    return if result.is_error || !result.success?

    ProviderAvailabilityEvidence.record_codex_success!(
      user: @chat.user,
      provider_account: provider.selected_provider_account,
      source: "chat_turn_success",
      model: active_chat.chat_model.presence || ProviderAvailabilityEvidence.codex_configured_model,
      chat_session: @chat,
      chat_message: @user_message,
      details: {
        outcome: result.outcome,
        session_id: result.session_id
      }
    )
    App::ProviderAvailability.broadcast_changed(
      user: @chat.user,
      provider: "codex",
      provider_account: provider.selected_provider_account
    )
  rescue StandardError => e
    Rails.logger.warn("[ProviderAvailabilityEvidence] failed to record Codex chat success for ChatSession ##{@chat.id}: #{e.class}: #{e.message}")
  end

  def provider_with_turn_context(provider, attachment_context, agent_env)
    provider.class.new(
      chat: active_chat,
      runner: self.class.agent_runner,
      image_paths: attachment_context.fetch(:image_paths),
      file_paths: attachment_context.fetch(:file_paths),
      env: agent_env
    )
  end

  def cli_invocation_env(provider)
    return {} if isolated_plugin_workspace?

    {
      "SYRUS_CLI_URL" => app_api_url,
      "SYRUS_CLI_INVOCATION_CONTEXT" => McpInvocationContext.issue_for_app_chat(
        @chat,
        current_message: @user_message,
        provider: provider.provider,
        expires_in: AgentInvocation::DEFAULT_TIMEOUT_SECONDS.seconds
      )
    }.compact
  end

  def app_api_url
    host = ENV["SYRUS_APP_HOST"].to_s.sub(%r{/\z}, "")
    return if host.blank?
    return host if host.match?(%r{\Ahttps?://}i)

    scheme = ActiveModel::Type::Boolean.new.cast(ENV.fetch("SYRUS_ASSUME_SSL", "true")) ? "https" : "http"
    "#{scheme}://#{host}"
  end

  def resume_session_id_for(_provider)
    return if ephemeral_agent_turn? || authorization_continuation_turn?

    @chat.provider_session_metadata&.session_id
  end

  def authorization_continuation_turn?
    @user_message.content.is_a?(Hash) && @user_message.content["authorization_continuation"] == true
  end

  def refresh_attached_repository_checkouts!(workspace_path)
    repositories_path = Pathname(workspace_path).join("repositories")

    @chat.attached_repositories.each do |repository|
      next unless repositories_path.join(repository.owner, repository.name, ".git").directory?

      ChatWorkspace.attach_repository!(@chat, repository)
    rescue => e
      Rails.logger.warn("[ChatTurnJob] checkout refresh failed for chat ##{@chat.id} #{repository.slug}: #{e.class}: #{e.message}")
    end
  end

  def prompt_for(parent_session_id, user_text:)
    snapshot = AgentEnvironmentSnapshot.for_chat(repository: active_chat.repository, chat_session: @chat)
    goal_context = Prompts::ChatGoalContext.new(chat_session: @chat, current_message: @user_message).to_s
    if proposal_outcome_message?
      chat_system = Prompts::ChatSystem.new(
        repository: active_chat.repository, chat_session: @chat, current_message: @user_message
      )
      prompt = [ chat_system.plugin_guidance.presence, proposal_outcome_prompt(snapshot: snapshot, user_text: user_text) ]
        .compact.join("\n\n---\n\n")
      return with_plugin_prompt_suffix(prompt)
    end

    if @skill_invocation
      return with_plugin_prompt_suffix([ snapshot, system_guidance(parent_session_id), goal_context, chat_history_fallback, skill_invocation_text ]
        .compact.join("\n\n---\n\n"))
    end

    plugin_orientation = plugin_turn_orientation(user_note: user_text)
    if plugin_orientation
      return with_plugin_prompt_suffix([ snapshot, system_guidance(parent_session_id), goal_context, chat_history_fallback, plugin_orientation ]
        .compact.join("\n\n---\n\n"))
    end

    if parent_session_id.present?
      elaboration_guidance = Prompts::ChatSystem.new(
        repository: active_chat.repository, chat_session: @chat, current_message: @user_message
      ).elaboration_guidance
      return with_plugin_prompt_suffix([ snapshot, elaboration_guidance.presence, coding_mode_guidance, goal_context, chat_history_fallback, user_text ].compact.join("\n\n---\n\n"))
    end

    chat_system = Prompts::ChatSystem.new(
      repository: active_chat.repository, chat_session: @chat, current_message: @user_message
    )
    with_plugin_prompt_suffix([ chat_system.to_s, coding_mode_guidance, goal_context, chat_history_fallback, user_text ].compact.join("\n\n---\n\n"))
  end

  def with_plugin_prompt_suffix(prompt)
    suffix = Prompts::ChatSystem.new(
      repository: active_chat.repository, chat_session: @chat, current_message: @user_message
    ).plugin_prompt_suffix.presence
    [ prompt, suffix ].compact.join("\n\n---\n\n")
  end

  # Some messages are not really "the user said this" -- a walkthrough video is
  # posted as a real chat message, and the turn it triggers should orient the
  # agent to pull the analysis with its own tools rather than paste it in as a
  # fake user message. The plugin that owns such a message says so here.
  #
  # First non-nil wins and replaces the user's text for this turn. Nearly every
  # message is claimed by nobody, which is the fast path.
  def plugin_turn_orientation(user_note:)
    Syrus::Plugin::ChatIntegration.contributions(:turn_orientations).each do |provider|
      text = Syrus::PluginInvocation.value(Syrus::PluginInvocation.call(
        extension_point: :chat_turn_orientation, provider:, operation: :chat_turn_orientation, on_decline: nil
      ) do
        provider.chat_turn_orientation(chat_session: @chat, message: @user_message, user_note: user_note)
      end)
      return text if text.present?
    end

    nil
  end

  # Full system prompt for a fresh session; the compact elaboration guidance when
  # resuming (the resumed session already carries the full system context).
  def system_guidance(parent_session_id)
    chat_system = Prompts::ChatSystem.new(
      repository: active_chat.repository, chat_session: @chat, current_message: @user_message
    )
    base = parent_session_id.present? ? chat_system.elaboration_guidance.presence : chat_system.to_s
    coding = coding_mode_guidance
    [ base, coding ].compact.join("\n\n")
  end

  def coding_mode_active?
    Feature.coding_mode_enabled? && @chat.coding? && @chat.repository.present?
  end

  def ensure_coding_checkout!
    ChatWorkspace.ensure_coding_checkout!(@chat, @chat.repository)
  rescue StandardError => e
    @coding_checkout_setup_error = "#{e.class}: #{e.message}"
    Rails.logger.warn("[ChatTurnJob] coding checkout setup failed for chat ##{@chat.id}: #{e.class}: #{e.message}")
  end

  def update_coding_checkout_uncommitted_state!
    return unless coding_mode_active?
    return unless @chat.coding_checkout_branch.present?

    path = ChatWorkspace.repo_path_for(@chat, @chat.repository)
    uncommitted = ChatWorkspace.uncommitted_changes?(path)
    return if @chat.coding_checkout_uncommitted == uncommitted

    @chat.update_columns(coding_checkout_uncommitted: uncommitted, updated_at: Time.current)
    @chat.broadcast_header
  rescue StandardError => e
    Rails.logger.warn("[ChatTurnJob] coding checkout state check failed for chat ##{@chat.id}: #{e.class}: #{e.message}")
  end

  def coding_mode_guidance
    return nil unless Feature.coding_mode_enabled?
    return nil unless @chat.coding?

    Prompts::ChatCodingMode.new(chat_session: @chat, setup_error: @coding_checkout_setup_error).to_s
  end

  # Resolves the newest user message as a possible `/skill-name key=value
  # ...` slash command. Returns nil for an ordinary message (not a command,
  # no repository attached) so the caller falls through to a normal turn
  # unchanged; otherwise returns the full Skills::ChatInvocation::Result,
  # including non-ready statuses the caller surfaces as a system message.
  def resolve_skill_invocation
    return nil unless @user_message.content.is_a?(Hash)

    text = @user_message.content["text"].to_s
    return nil if text.blank?

    result = Skills::ChatInvocation.resolve(chat_session: @chat, text: text)
    result.status == :not_a_command ? nil : result
  end

  def skill_invocation_text
    Prompts::ChatSkillInvocation.new(
      resolution: @skill_invocation.resolution,
      args: @skill_invocation.args
    ).to_s
  end

  # Records which skill definition resolved (built-in vs. repo override) as
  # a synthetic tool_use/tool_result pair in the same shape record_agent_event
  # writes for real agent tool calls, so it renders in the chat's ordinary
  # tool-call trace — the provenance requirement elsewhere in this Epic.
  def record_skill_provenance!(resolution)
    tool_use_id = "skill-resolve-#{SecureRandom.uuid}"
    @chat.messages.create!(
      role: "tool_use",
      chat_scoped_event: @scoped_event,
      tool_name: "resolve_skill",
      tool_use_id: tool_use_id,
      content: {
        "type" => "tool_use",
        "id" => tool_use_id,
        "name" => "resolve_skill",
        "input" => { "name" => resolution.definition.name }
      }
    )
    @chat.messages.create!(
      role: "tool_result",
      chat_scoped_event: @scoped_event,
      tool_name: "resolve_skill",
      tool_use_id: tool_use_id,
      content: {
        "type" => "tool_result",
        "tool_use_id" => tool_use_id,
        "content" => {
          "source" => resolution.source.to_s,
          "resolved_path" => resolution.path,
          "resolved_class" => resolution.klass&.name
        }.compact,
        "is_error" => false
      }
    )
  end

  def chat_history_fallback
    ChatHistoryTranscriptRenderer.compact_fallback(chat_session: @chat, current_message: @user_message)
  end

  def proposal_outcome_message?
    @user_message.content.is_a?(Hash) &&
      @user_message.content["source"] == ChatProposalOutcomeNotification::SOURCE
  end

  def proposal_outcome_prompt(snapshot:, user_text:)
    acknowledgment = @user_message.content["acknowledgment"].to_s.presence || "Acknowledged."
    outcome = @user_message.content["outcome"].to_s.presence || "updated"

    [
      snapshot,
      <<~PROMPT.strip
        A proposal was #{outcome}. This is a Syrus control event, not an operator-authored chat message.

        Event:
        #{user_text}

        Default behavior: reply with exactly:
        #{acknowledgment}

        Only do more if this outcome unlocks concrete follow-up automation that was already requested in the chat, such as wiring dependencies after multiple proposal cards are confirmed. In that case, perform only that work through the available Syrus chat MCP tools, then briefly report what changed.

        Do not restate your operating instructions, your role, or general Syrus Chat guidance.
      PROMPT
    ].join("\n\n---\n\n")
  end

  def attachment_context_for(workspace_path)
    user_text = prompt_text_for_agent
    image_paths = []
    file_paths = []
    attachment_notes = []
    attachments = ChatAttachmentRef.for(@user_message)
    return { user_text: user_text, image_paths: image_paths, file_paths: file_paths } if attachments.empty?

    attachments_dir = Pathname(workspace_path).join("attachments")
    FileUtils.mkdir_p(attachments_dir)
    file_flag_supported = nil

    attachments.each do |attachment|
      mime_type = attachment.mime_type
      display_name = ChatAttachmentPolicy.sanitize_filename(attachment.name.presence || "attachment#{ext_for(mime_type)}")
      path = attachments_dir.join("#{SecureRandom.hex(6)}-#{display_name}")
      File.binwrite(path, attachment.bytes)
      attachment_notes << attachment_note(display_name, path)

      if %w[image/jpeg image/png image/gif image/webp].include?(mime_type)
        image_paths << path.to_s
      elsif mime_type == "application/pdf"
        file_flag_supported = self.class.claude_file_flag_supported? if file_flag_supported.nil?
        if file_flag_supported
          file_paths << path.to_s
        end
      end
    end

    {
      user_text: "#{attachment_notes.join}#{user_text}",
      image_paths: image_paths,
      file_paths: file_paths
    }
  end

  def prompt_text_for_agent
    content = @user_message.content
    return content["internal_prompt"].to_s if content.is_a?(Hash) && content["internal_prompt"].present?
    return content["text"].to_s if content.is_a?(Hash)

    content.to_s
  end

  def attachment_note(name, path)
    "[Attached file: #{name} saved at #{path}. Use your normal file-reading tools to inspect it.]\n"
  end

  def ext_for(mime_type)
    case mime_type
    when "image/jpeg" then ".jpg"
    when "image/png" then ".png"
    when "image/gif" then ".gif"
    when "image/webp" then ".webp"
    when "application/pdf" then ".pdf"
    else ""
    end
  end

  # Claude resumed sessions derive MCP tool prefixes from the configured
  # command basename (stdio) or config key (http), so both transports keep
  # the same two server keys -- "syrus-chat-sidecar" / "syrus-chat-deferred-sidecar" --
  # regardless of which one #chat_mcp_transport_decision picks for this turn.
  def with_chat_mcp_config(provider)
    decision = chat_mcp_transport_decision(provider)
    Tempfile.create([ "syrus-chat-mcp-#{@chat.id}-", ".json" ]) do |f|
      PerformanceLogging.phase("chat_startup.mcp_config_write", chat_session_id: @chat.id, capture_host_pressure: true) do
        f.write({ mcpServers: chat_mcp_servers(decision) }.to_json)
        f.flush
      end
      yield f.path
    end
  end

  def chat_mcp_servers(decision)
    {
      "syrus-chat-sidecar" => chat_mcp_server_config(decision, tier: "essential", always_load: true),
      "syrus-chat-deferred-sidecar" => chat_mcp_server_config(decision, tier: "deferred", always_load: false)
    }
  end

  def chat_mcp_server_config(decision, tier:, always_load:)
    if decision&.persistent?
      persistent_chat_server_config(decision, tier: tier, always_load: always_load)
    else
      stdio_chat_server_config(tier: tier, always_load: always_load)
    end
  end

  def stdio_chat_server_config(tier:, always_load:)
    server_name = tier == "deferred" ? "syrus-chat-deferred-sidecar" : "syrus-chat-sidecar"
    {
      type: "stdio",
      command: Rails.root.join("bin/syrus-mcp-proxy").to_s,
      args: [],
      env: stdio_chat_proxy_env(tier: tier),
      alwaysLoad: always_load
    }
  rescue StandardError => e
    Rails.logger.warn("[ChatTurnJob] chat stdio MCP fallback unavailable for chat ##{@chat.id}: #{e.class}: #{e.message}")
    {
      type: "stdio",
      command: Rails.root.join("bin/syrus-mcp-unavailable").to_s,
      args: [],
      env: unavailable_chat_mcp_env(server_name: server_name),
      alwaysLoad: always_load
    }
  end

  # Providers that can speak HTTP MCP directly get PersistentMcpDaemon's HTTP
  # endpoint. Stdio-only providers get bin/syrus-mcp-proxy, a secret-free bridge
  # to the same daemon, instead of spawning the Rails sidecar process under the
  # agent's scrubbed environment.
  def persistent_chat_server_config(decision, tier:, always_load:)
    return persistent_chat_http_server_config(decision, tier: tier, always_load: always_load) if persistent_http_transport_supported?

    persistent_chat_proxy_server_config(decision, tier: tier, always_load: always_load)
  end

  def persistent_chat_http_server_config(decision, tier:, always_load:)
    {
      type: "http",
      url: persistent_chat_mcp_url,
      headers: { PersistentMcpDaemon::INVOCATION_CONTEXT_HEADER => mint_chat_invocation_context_token(decision, tier: tier) },
      alwaysLoad: always_load
    }
  end

  def persistent_chat_proxy_server_config(decision, tier:, always_load:)
    {
      type: "stdio",
      command: Rails.root.join("bin/syrus-mcp-proxy").to_s,
      args: [],
      env: persistent_chat_proxy_env(decision, tier: tier),
      alwaysLoad: always_load
    }
  end

  def persistent_chat_proxy_env(decision, tier:)
    AgentSidecarEnvironment.build(extra: {
      "SYRUS_MCP_PROXY_URL" => persistent_chat_mcp_url,
      "SYRUS_MCP_PROXY_INVOCATION_CONTEXT" => mint_chat_invocation_context_token(decision, tier: tier),
      "PATH" => ENV["PATH"]
    }.compact)
  end

  def stdio_chat_proxy_env(tier:)
    fallback = chat_mcp_stdio_fallback
    AgentSidecarEnvironment.build(extra: {
      "SYRUS_MCP_PROXY_URL" => fallback.url,
      "SYRUS_MCP_PROXY_INVOCATION_CONTEXT" => mint_chat_stdio_fallback_token(fallback, tier: tier),
      "PATH" => ENV["PATH"]
    }.compact)
  end

  def chat_mcp_stdio_fallback
    @chat_mcp_stdio_fallback ||= ChatMcpStdioFallback.server
  end

  def persistent_chat_mcp_url
    "http://#{PersistentMcpDaemon.host}:#{PersistentMcpDaemon.port}#{PersistentMcpDaemon::MCP_PATH}"
  end

  def mint_chat_invocation_context_token(decision, tier:)
    McpInvocationContext.issue_for_chat(
      @chat,
      worker_id: decision.daemon_identity["worker_id"],
      current_message: @user_message,
      scoped_event_id: @scoped_event&.id,
      tier: tier,
      provider: active_chat.effective_chat_provider,
      expires_in: AgentInvocation::DEFAULT_TIMEOUT_SECONDS.seconds
    )
  end

  def mint_chat_stdio_fallback_token(fallback, tier:)
    McpInvocationContext.issue_for_chat(
      @chat,
      worker_id: fallback.identity.fetch(:worker_id),
      current_message: @user_message,
      scoped_event_id: @scoped_event&.id,
      tier: tier,
      provider: active_chat.effective_chat_provider,
      expires_in: AgentInvocation::DEFAULT_TIMEOUT_SECONDS.seconds
    )
  end

  # Memoized per turn. Chat always asks the selector so feature-disabled and
  # daemon-unhealthy stdio fallback turns leave the same explicit diagnostics
  # as persistent turns.
  def chat_mcp_transport_decision(provider)
    return @chat_mcp_transport_decision if defined?(@chat_mcp_transport_decision)

    @chat_mcp_transport_decision = compute_chat_mcp_transport_decision(provider)
  end

  def compute_chat_mcp_transport_decision(provider)
    decision = ChatMcpTransportSelector.select
    log_chat_mcp_transport_decision!(decision)
    decision
  end

  # Only Claude chat sessions have direct HTTP MCP transport wiring. Other
  # providers still use the persistent daemon through bin/syrus-mcp-proxy.
  def persistent_http_transport_supported?
    active_chat.effective_chat_provider == "claude"
  end

  # Records where existing chat diagnostics already surface it: the chat's
  # `artifacts` column (inspectable the same way SubmitArtifactTool's
  # typed_artifacts are, see ChatSession#artifact) and a Rails log line --
  # warn-level specifically for a stdio fallback so "feature enabled with
  # daemon failure" is greppable via read_syrus_logs, not just via manual
  # inspection.
  def log_chat_mcp_transport_decision!(decision)
    tool_context = McpToolContext.from_chat_session(@chat)
    expected_tools = %i[essential deferred].to_h do |tier|
      names = Mcp::Sidecar.chat_tool_names(@chat, tier: tier).sort
      [ tier.to_s, { "count" => names.size, "names" => names } ]
    end
    exposed_tools = decision.persistent? ? persistent_mcp_exposed_tools(decision) : expected_tools
    comparison = compare_mcp_tool_surfaces(expected_tools, exposed_tools)
    @chat.set_artifact!("mcp_transport", {
      "transport" => decision.transport.to_s,
      "reason" => decision.reason,
      "stdio_fallback" => decision.stdio? ? "proxy" : nil,
      "expected_tools" => expected_tools,
      "exposed_tools" => exposed_tools,
      "tool_surface_match" => comparison.values.all? { |tier| tier["match"] },
      "tool_surface_comparison" => comparison,
      "agent_role" => tool_context.role,
      "granted_capabilities" => tool_context.granted_capabilities.sort,
      "checked_at" => Time.current.utc.iso8601
    }.compact)

    tool_diagnostics = exposed_tools.map do |tier, payload|
      "#{tier}_tool_count=#{payload.fetch('count')} #{tier}_tools=#{payload.fetch('names').join(',')}"
    end.join(" ")
    coworker_diagnostics = if tool_context.role == AgentRole::COWORKER_CHAT
      " role=coworker_chat capabilities=#{tool_context.granted_capabilities.sort.join(',')}"
    else
      ""
    end
    if decision.persistent? && comparison.values.any? { |tier| !tier["match"] }
      Rails.logger.warn("[ChatTurnJob] mcp_transport=persistent chat_id=#{@chat.id} daemon_worker_id=#{decision.daemon_identity&.dig('worker_id')} tool_surface_mismatch=#{comparison.to_json}#{coworker_diagnostics} #{tool_diagnostics}")
    elsif decision.persistent?
      Rails.logger.info("[ChatTurnJob] mcp_transport=persistent chat_id=#{@chat.id} daemon_worker_id=#{decision.daemon_identity&.dig('worker_id')}#{coworker_diagnostics} #{tool_diagnostics}")
    else
      Rails.logger.warn("[ChatTurnJob] mcp_transport=stdio chat_id=#{@chat.id} reason=#{decision.reason}#{coworker_diagnostics} #{tool_diagnostics}")
    end
  rescue StandardError => e
    Rails.logger.warn("[ChatTurnJob] failed to record mcp transport decision for chat ##{@chat.id}: #{e.class}: #{e.message}")
  end

  def persistent_mcp_exposed_tools(decision)
    %i[essential deferred].to_h do |tier|
      token = mint_chat_invocation_context_token(decision, tier: tier)
      uri = URI(persistent_chat_mcp_url)
      request = Net::HTTP::Post.new(uri)
      request["Content-Type"] = "application/json"
      request["Accept"] = "application/json, text/event-stream"
      request[PersistentMcpDaemon::INVOCATION_CONTEXT_HEADER] = token
      request.body = { jsonrpc: "2.0", id: "tool-inventory-#{tier}", method: "tools/list" }.to_json
      response = Net::HTTP.start(
        uri.hostname, uri.port, use_ssl: uri.scheme == "https",
        open_timeout: PersistentMcpTransportSelector::OPEN_TIMEOUT,
        read_timeout: PersistentMcpTransportSelector::READ_TIMEOUT
      ) { |http| http.request(request) }
      raise "daemon tool inventory returned HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)

      payload = JSON.parse(response.body)
      raise "daemon tool inventory failed: #{payload['error'].inspect}" if payload["error"]

      names = Array(payload.dig("result", "tools")).filter_map { |tool| tool["name"].presence }.sort
      names -= %w[daemon_ping daemon_invocation_context]
      [ tier.to_s, { "count" => names.size, "names" => names } ]
    rescue StandardError => e
      [ tier.to_s, { "count" => 0, "names" => [], "error" => "#{e.class}: #{e.message}" } ]
    end
  end

  def compare_mcp_tool_surfaces(expected_tools, exposed_tools)
    expected_tools.each_with_object({}) do |(tier, expected), comparison|
      exposed = exposed_tools.fetch(tier)
      missing = expected.fetch("names") - exposed.fetch("names")
      unexpected = exposed.fetch("names") - expected.fetch("names")
      comparison[tier] = {
        "match" => exposed["error"].blank? && missing.empty? && unexpected.empty?,
        "missing" => missing,
        "unexpected" => unexpected,
        "error" => exposed["error"]
      }.compact
    end
  end

  def unavailable_chat_mcp_env(server_name:)
    AgentSidecarEnvironment.build(extra: {
      "SYRUS_MCP_UNAVAILABLE_SERVER_NAME" => server_name,
      "SYRUS_MCP_UNAVAILABLE_MESSAGE" => "Chat MCP tools are unavailable because the proxy-backed stdio compatibility daemon could not start; the legacy Rails stdio sidecar is not used under an agent-visible scrubbed environment.",
      "PATH" => ENV["PATH"]
    }.compact)
  end

  def with_git_askpass_env
    env = { "GIT_TERMINAL_PROMPT" => "0" }
    return yield env if isolated_plugin_workspace?

    repository = @chat.repository
    return yield env unless repository

    askpass_path = nil
    Tempfile.create([ "git-askpass-#{SecureRandom.uuid}-", ".sh" ], Dir.tmpdir) do |file|
      askpass_path = file.path
      token = GithubClient.for(repository: repository, user: @chat.user).access_token
      file.write("#!/bin/sh\necho \"x-access-token:#{token}\"\n")
      file.flush
      File.chmod(0o700, askpass_path)
      yield env.merge("GIT_ASKPASS" => askpass_path)
    ensure
      FileUtils.rm_f(askpass_path) if askpass_path
    end
  end

  def isolated_plugin_workspace? = @turn_lifecycle&.isolated_workspace? == true

  def active_chat = @agent_chat || @chat
  def ephemeral_agent_turn? = active_chat.respond_to?(:ephemeral_agent_turn?) && active_chat.ephemeral_agent_turn?

  def record_agent_event(chunk, kind: nil, tool_name: nil, tool_input: nil,
                         tool_result_content: nil, tool_result_error: nil,
                         tool_use_id: nil, thinking: nil, signature: nil,
                         mcp_servers: nil, **)
    @last_stop_request_polled_at = nil
    return if stop_requested?(force: true)

    @transcript_filter ||= ToolTranscriptFilter.new
    if @transcript_filter.omit?(tool_name, tool_use_id)
      tool_input = {}
      tool_result_content = @transcript_filter.chat_result(tool_result_content, @chat.id)
    end

    case kind.to_s
    when "thinking"
      block = { "type" => "thinking", "thinking" => thinking.to_s }
      block["signature"] = signature if signature.present?
      @current_assistant_content << block
    when "assistant_text"
      return if scoped_event_dismissed?
      record_first_assistant_message!
      @current_assistant_content << { "type" => "text", "text" => chunk.to_s }
    when "tool_call"
      return if tool_name.blank?

      flush_current_assistant_content!
      record_transcript_mcp_tool_call(tool_name: tool_name, tool_use_id: tool_use_id, tool_input: tool_input)
      @chat.messages.create!(
        role: "tool_use",
        chat_scoped_event: @scoped_event,
        tool_name: tool_name,
        tool_use_id: tool_use_id,
        content: {
          "type" => "tool_use",
          "id" => tool_use_id.to_s,
          "name" => tool_name.to_s,
          "input" => tool_input || {}
        }
      )
    when "tool_result"
      return if tool_name.blank? && tool_use_id.blank? && tool_result_content.blank?

      flush_current_assistant_content!
      record_transcript_mcp_tool_result(tool_name: tool_name,
                                        tool_use_id: tool_use_id,
                                        tool_result_content: tool_result_content,
                                        tool_result_error: tool_result_error)
      anchor_pending_action_to_tool_call!(tool_use_id, tool_result_content) unless tool_result_error == true
      @chat.messages.create!(
        role: "tool_result",
        chat_scoped_event: @scoped_event,
        tool_name: tool_name,
        tool_use_id: tool_use_id,
        content: {
          "type" => "tool_result",
          "tool_use_id" => tool_use_id.to_s,
          "content" => tool_result_content,
          "is_error" => tool_result_error == true
        }
      )
    else
      flush_current_assistant_content!
      record_required_server_ready!(mcp_servers) if mcp_servers.present?
      return if mcp_servers.present? &&
                mcp_servers.all? { |server| mcp_pending?(server["status"].to_s) }

      create_message!("system", system_content_for(chunk, mcp_servers: mcp_servers))
    end
  end

  # Persistent-mode calls are recorded authoritatively at the daemon's own
  # dispatch boundary (PersistentMcpDaemon::ChatToolDispatch), which sees
  # every call/result synchronously and can capture rejections (invalid
  # invocation context, tier/role authorization) that never make it into
  # this transcript as a clean tool_call/tool_result pair. Recording again
  # here from the transcript would double-count the same call under a
  # different (transcript-derived) tool_use_id, so this transcript path
  # stays the source of truth only for stdio-mode turns.
  def record_transcript_mcp_usage?
    !@chat_mcp_transport_decision&.persistent?
  end

  def record_transcript_mcp_tool_call(tool_name:, tool_use_id:, tool_input:)
    return unless record_transcript_mcp_usage? && mcp_tool_name?(tool_name)

    McpToolUsageRecorder.record_chat_tool_call(
      chat_session: @chat,
      tool_name: tool_name,
      tool_use_id: tool_use_id,
      tool_input: tool_input,
      provider: active_chat.effective_chat_provider,
      sidecar_mode: "stdio"
    )
  rescue StandardError => e
    Rails.logger.warn("[McpToolUsageRecorder] chat transcript call record skipped: #{e.class}: #{e.message}")
  end

  def record_transcript_mcp_tool_result(tool_name:, tool_use_id:, tool_result_content:, tool_result_error:)
    return unless record_transcript_mcp_usage? && (mcp_tool_name?(tool_name) || mcp_tool_result_id?(tool_use_id))

    McpToolUsageRecorder.record_chat_tool_result(
      chat_session: @chat,
      tool_name: tool_name,
      tool_use_id: tool_use_id,
      content: tool_result_content,
      error: tool_result_error == true,
      provider: active_chat.effective_chat_provider,
      sidecar_mode: "stdio"
    )
  rescue StandardError => e
    Rails.logger.warn("[McpToolUsageRecorder] chat transcript result record skipped: #{e.class}: #{e.message}")
  end

  def mcp_tool_name?(tool_name)
    name = tool_name.to_s
    name.start_with?("mcp__") || name.include?(".")
  end

  def mcp_tool_result_id?(tool_use_id)
    tool_use_id.present? && McpToolUsage.where(chat_session: @chat, tool_use_id: tool_use_id.to_s).exists?
  end

  def anchor_pending_action_to_tool_call!(tool_use_id, tool_result_content)
    pending_action_id = ChatPendingAction.pending_action_id_from_tool_result(tool_result_content)
    ChatPendingAction.anchor_to_tool_call!(
      chat_session: @chat,
      pending_action_id: pending_action_id,
      tool_use_id: tool_use_id
    )
  end

  def flush_current_assistant_content!
    if scoped_event_dismissed?
      @current_assistant_content = []
      return
    end
    return if @current_assistant_content.nil? || @current_assistant_content.empty?
    if @chat.reload.archived_turn?(@user_message.id)
      @current_assistant_content = []
      return
    end

    blocks = @current_assistant_content.dup
    @current_assistant_content = []
    attributes = { role: "assistant", content: blocks }
    unless @scoped_event
      @chat.messages.create!(**attributes)
      return
    end

    @scoped_event.with_lock do
      next if @scoped_event.terminal_delivery?

      @chat.messages.create!(**attributes, chat_scoped_event: @scoped_event, chat_turn_message: @user_message)
    end
  end

  def system_content_for(chunk, mcp_servers:)
    content = { text: chunk.to_s }
    return content unless mcp_servers.present?

    stderr = mcp_stderr_for(mcp_servers)
    content = content.merge(mcp_health: mcp_health_for(mcp_servers))
    return content if stderr.blank?

    content.merge(
      text: "#{chunk}\n\n[mcp_sidecar_stderr]\n#{stderr}",
      mcp_sidecar_stderr: stderr
    )
  end

  def mcp_health_for(servers)
    Array(servers).filter_map do |server|
      name = server["name"].to_s
      status = server["status"].to_s.presence || "unknown"
      next if name.blank?

      tool_names = mcp_tool_names_for(name)
      {
        "name" => name,
        "status" => status,
        "available_tools" => mcp_available?(status) ? tool_names : [],
        "pending_tools" => mcp_pending?(status) ? tool_names : [],
        "unavailable_tools" => mcp_unavailable?(status) ? tool_names : []
      }
    end
  end

  def mcp_tool_names_for(name)
    return Mcp::Sidecar.chat_tool_names(@chat, tier: :essential) if name == "syrus-chat-sidecar"
    return Mcp::Sidecar.chat_tool_names(@chat, tier: :deferred) if name == "syrus-chat-deferred-sidecar"

    []
  end

  def mcp_stderr_for(servers)
    Array(servers).filter_map do |server|
      status = server["status"].to_s
      next unless mcp_unavailable?(status)

      name = server["name"].to_s
      next if name.blank?

      stderr = McpSidecarLog.tail_chat(
        @chat.id,
        message_id: @user_message.id,
        server_name: name
      )
      next if stderr.blank?

      "#{name}:\n#{stderr}"
    end.join("\n\n")
  end

  def mcp_available?(status)
    status.in?(%w[connected running ready])
  end

  def mcp_pending?(status)
    status == "pending"
  end

  def mcp_unavailable?(status)
    !mcp_available?(status) && !mcp_pending?(status)
  end

  # Records the two McpStartupTiming phases only the agent-side process can
  # observe directly (the sidecar side records the other six -- see
  # Mcp::Sidecar#record_startup_timing_phases!/#configure_mcp_startup_instrumentation!)
  # plus the "the whole thing worked" first-reply milestone.
  def record_mcp_startup_phase!(phase:, provider: active_chat.effective_chat_provider, server_name: nil, tier: nil, metadata: {})
    McpStartupTiming.record!(
      phase: phase,
      provider: provider,
      server_name: server_name,
      tier: tier,
      chat_session_id: @chat.id,
      chat_message_id: @user_message.id,
      metadata: metadata
    )
  end

  def record_first_assistant_message!
    return if @first_assistant_message_recorded

    @first_assistant_message_recorded = true
    record_mcp_startup_phase!(phase: "first_assistant_message")
  end

  # ChatTurnJob has no separate "required tools" allowlist the way the
  # workflow-side ClaudeInvocation#required_mcp_tools does (chat's essential
  # tier is itself the closest analog to "required"), so this fires once per
  # MCP server name -- essential and deferred alike, each tagged by its own
  # server_name -- the first time it's observed connected/running/ready,
  # rather than gating on a narrower required-tool list.
  def record_required_server_ready!(servers)
    Array(servers).each do |server|
      name = server["name"].to_s
      next if name.blank? || @mcp_ready_server_names.include?(name)
      next unless mcp_available?(server["status"].to_s)

      @mcp_ready_server_names << name
      record_mcp_startup_phase!(phase: "required_server_ready", server_name: name)
    end
  end

  # Unambiguous timeout/failure attribution for an MCP-related startup
  # problem: logs the earliest McpStartupTiming::PHASES entry this turn
  # never reached, so "the sidecar never connected" vs. "it connected but
  # the tool inventory never arrived" vs. "everything connected but the
  # agent never said anything" are distinguishable from the logs alone.
  def log_mcp_startup_stall!(result)
    return unless result.outcome.to_s == "mcp_sidecar_failed" || result.timed_out || result.silent_timed_out

    McpStartupTiming.log_stalled_phase!(chat_session_id: @chat.id, chat_message_id: @user_message.id)
  end

  def stop_requested?(force: false)
    return true if @cancelled

    if !force && @last_stop_request_polled_at && @last_stop_request_polled_at > STOP_REQUEST_POLL_INTERVAL.ago
      return false
    end

    @last_stop_request_polled_at = Time.current unless force
    @chat.reload
    if @chat.archived_turn?(@user_message.id)
      @cancelled = true
      @current_assistant_content = []
      return true
    end
    return false unless @chat.stop_requested_at && @chat.stop_requested_at > @stop_request_cutoff_at

    unless @cancelled
      @cancelled = true
      flush_current_assistant_content!
      close_dangling_tool_calls!("operator_cancelled")
      create_message!("system", text: "Cancelled by operator.")
    end
    true
  end

  def create_terminal_failure_message!(exception: nil, result: nil, provider: nil)
    return unless @chat && @user_message

    @chat.reload
    turn_in_flight = @chat.turn_in_flight?
    closed_tool_calls = close_dangling_tool_calls!("turn_failed")
    return unless turn_in_flight || closed_tool_calls.positive?

    create_message!("system", terminal_failure_content(exception: exception, result: result, provider: provider))
  end

  def create_message!(role, content)
    return if @chat.reload.archived_turn?(@user_message.id)

    @chat.messages.create!(role: role, content: content.stringify_keys, chat_scoped_event: @scoped_event)
  end

  def scoped_event_for(message)
    event_id = Integer(message.content.to_h["scoped_event_id"], exception: false)
    return unless event_id

    ChatScopedEvent.find_by(id: event_id, chat_session_id: message.chat_session_id, delivery_state: "enqueued")
  end

  def scoped_event_dismissed?
    @scoped_event&.reload&.dismissed? == true
  end

  def finalize_scoped_event_delivery!(result)
    return unless @scoped_event
    if scoped_event_dismissed?
      discard_scoped_event_assistant_messages!
      @turn_completed_successfully = true
      return
    end

    if result&.success?
      @scoped_event.with_lock do
        assistant_message = current_turn_scoped_event_assistant_messages.last
        if assistant_message
          delivered = @scoped_event.mark_delivered!(chat_message: assistant_message)
          winning_message_id = delivered ? assistant_message.id : @scoped_event.chat_message_id
          discard_scoped_event_assistant_messages!(except_id: winning_message_id)
        else
          discard_scoped_event_assistant_messages!(except_id: @scoped_event.chat_message_id)
          @scoped_event.mark_delivery_failed!("live agent completed without a visible response or explicit dismissal") unless @scoped_event.terminal_delivery?
        end
      end
    else
      fail_scoped_event_delivery!(result&.final_text.presence || "live agent delivery failed")
    end
  end

  def finalize_interrupted_scoped_event!
    return unless @scoped_event
    if @scoped_event.reload.dismissed?
      discard_scoped_event_assistant_messages!
      return
    end
    return unless @scoped_event.delivery_state == "enqueued"

    reason = @cancelled ? "event-triggered turn was cancelled" : "event-triggered turn ended before delivery or dismissal"
    fail_scoped_event_delivery!(reason)
  end

  def fail_scoped_event_delivery!(reason)
    return unless @scoped_event

    @scoped_event.with_lock do
      discard_scoped_event_assistant_messages!(except_id: @scoped_event.chat_message_id)
      return if @scoped_event.terminal_delivery?

      @scoped_event.mark_delivery_failed!(reason)
    end
  end

  def scoped_event_assistant_messages
    return ChatMessage.none unless @scoped_event

    @chat.messages.active.where(role: "assistant", chat_scoped_event_id: @scoped_event.id).order(:id)
  end

  def current_turn_scoped_event_assistant_messages
    return ChatMessage.none unless @scoped_event && @user_message

    scoped_event_assistant_messages.where(chat_turn_message_id: @user_message.id)
  end

  def discard_scoped_event_assistant_messages!(except_id: nil)
    assistant_messages = scoped_event_assistant_messages
    assistant_messages = assistant_messages.where.not(id: except_id) if except_id
    assistant_messages = assistant_messages.to_a
    assistant_messages.each_with_index do |message, index|
      message.soft_delete_by!(@scoped_event, broadcast: index == assistant_messages.length - 1)
    end
  end

  def close_dangling_tool_calls!(reason = ChatDanglingToolCallCloser::DEFAULT_REASON)
    ChatDanglingToolCallCloser.close!(chat_session: @chat, reason: reason)
  end

  def terminal_failure_content(exception:, result:, provider:)
    detail = result&.final_text.to_s.presence ||
      exception_detail(exception).presence ||
      "Agent turn failed."

    provider_name = provider&.provider.to_s.presence || active_chat.effective_chat_provider.to_s.presence
    model = ProviderUsageLimit.extract_model(detail, fallback: active_chat.chat_model)

    if result&.outcome.to_s == ProviderUsageLimit::OUTCOME
      message = ProviderUsageLimit.detail(provider: provider_name, model: model, message: detail)
      return {
        text: message,
        provider_error: {
          kind: ProviderUsageLimit::OUTCOME,
          provider: provider_name,
          model: model,
          halted: true,
          detail: detail
        }.compact
      }
    end

    {
      text: detail == "Agent turn failed." ? detail : "Agent turn failed: #{detail}",
      provider_error: {
        kind: result&.outcome.to_s.presence || exception&.class&.name,
        provider: provider_name,
        model: model,
        halted: false,
        detail: detail,
        process: process_failure_details(result)
      }.compact
    }
  end

  def process_failure_details(result)
    return nil unless result

    {
      outcome: result.process_outcome.presence,
      spawned_process_id: result.spawned_process_id,
      exit_status: result.exit_status,
      timed_out: result.timed_out == true,
      silent_timed_out: result.silent_timed_out == true,
      stopped: result.stopped == true,
      operator_killed: result.operator_killed == true,
      aliveness_failed: result.aliveness_failed == true
    }.compact
  end

  def exception_detail(exception)
    return nil unless exception

    "#{exception.class}: #{exception.message}"
  end

  def capture_session!(provider, result)
    return if @chat.reload.archived_turn?(@user_message.id)

    capture = provider.session_capture(result)
    return unless capture

    create_message!("system", text: capture.missing_message) if capture.missing_message.present?

    attrs = {
      provider: capture.provider,
      provider_account_id: provider.selected_provider_account&.id,
      session_id: capture.session_id,
      transcript_jsonl: capture.transcript_jsonl
    }

    session = if (existing = @chat.provider_session_metadata)
      ProviderSession.where(id: existing.id).update_all(attrs.merge(updated_at: Time.current))
      ProviderSession.metadata_only.find(existing.id)
    else
      @chat.create_provider_session!(attrs)
    end

    persist_optional_session_metadata(session, capture)
    backfill_sidechain_chat_messages!(capture)
  end

  # ChatMessage rows for this turn were already created live (see
  # #record_agent_event) before subagent transcript data existed --
  # apply the sidechain/parent_tool_use_id tags computed from the
  # post-turn normalized_messages now that they're available.
  def backfill_sidechain_chat_messages!(capture)
    return if capture.normalized_messages.blank?

    ChatMessageSidechainBackfiller.call(chat_session: @chat, normalized_messages: capture.normalized_messages)
  rescue StandardError => e
    Rails.logger.warn(
      "[chat_session] sidechain backfill failed chat_id=#{@chat.id} session_id=#{capture.session_id}: #{e.class}: #{e.message}"
    )
  end

  def persist_optional_session_metadata(session, capture)
    return unless provider_session_has_attribute?(:normalized_messages)
    return if capture.normalized_messages.nil?

    if JSON.generate(capture.normalized_messages).bytesize > 256.kilobytes
      Rails.logger.info(
        "[chat_session] skipping oversized normalized metadata " \
        "chat_id=#{@chat.id} session_id=#{capture.session_id}"
      )
      return
    end

    session.update!(normalized_messages: capture.normalized_messages)
  rescue StandardError => e
    Rails.logger.warn(
      "[chat_session] optional metadata capture failed " \
      "chat_id=#{@chat.id} session_id=#{capture.session_id}: #{e.class}: #{e.message}"
    )
  end

  def provider_session_has_attribute?(attribute)
    ProviderSession.attribute_names.include?(attribute.to_s)
  end

  def touch_chat!
    return if @chat.reload.archived_turn?(@user_message.id)

    @chat.update!(last_message_at: Time.current)
  end
end
