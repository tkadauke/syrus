class McpToolContext
  attr_reader :surface, :role, :user, :repository, :epic, :job, :workflow, :run, :chat_session,
              :allowed_memory_scopes, :allowed_repository_ids,
              :allowed_job_ids, :allowed_workflow_ids, :allowed_run_ids,
              :allowed_context_sources
  attr_reader :interactive
  attr_reader :agent_actor
  attr_reader :permission_authorization

  # The chat whose owner-facing records should be rendered. Most turns use
  # their own chat; delegated/hidden sessions may nominate their visible
  # origin chat while retaining +chat_session+ as the execution context.
  def owner_chat
    return chat_session unless chat_session&.respond_to?(:owner_facing_chat_session)

    chat_session.owner_facing_chat_session || chat_session
  end

  def initialize(surface:, role:, user:, repository: nil, epic: nil, job: nil,
                 workflow: nil, run: nil, chat_session: nil,
                 allowed_memory_scopes: [], allowed_repository_ids: [],
                 allowed_job_ids: nil, allowed_workflow_ids: nil,
                 allowed_run_ids: nil, allowed_chat_session_ids: nil,
                 allowed_context_sources: nil, granted_capabilities: [], capability_scopes: {}, interactive: false,
                 agent_actor: nil, permission_authorization: nil)
    @surface                = surface
    @role                   = role
    @user                   = user
    @repository             = repository
    @epic                   = epic
    @job                    = job
    @workflow               = workflow
    @run                    = run
    @chat_session           = chat_session
    @allowed_memory_scopes  = Array(allowed_memory_scopes).freeze
    @allowed_repository_ids = Array(allowed_repository_ids).freeze
    @allowed_job_ids        = allowed_job_ids
    @allowed_workflow_ids   = allowed_workflow_ids
    @allowed_run_ids        = allowed_run_ids
    @allowed_chat_session_ids = allowed_chat_session_ids
    @allowed_context_sources  = allowed_context_sources
    @grant_source             = granted_capabilities if granted_capabilities.respond_to?(:call)
    unless @grant_source
      @granted_capabilities   = Array(granted_capabilities).map(&:to_s).freeze
      @capability_scopes      = capability_scopes.stringify_keys.freeze
    end
    @interactive              = interactive
    @agent_actor              = agent_actor
    @permission_authorization = permission_authorization.to_h.stringify_keys.freeze
  end

  # Accepts a value or a callable; callables resolve (and memoize) on first
  # read so contexts that never consult them skip the query.
  def allowed_chat_session_ids
    @allowed_chat_session_ids = @allowed_chat_session_ids.call if @allowed_chat_session_ids.respond_to?(:call)
    @allowed_chat_session_ids
  end

  def invocation_allowed_job_ids = run? ? [ job.id ] : (chat? ? [] : allowed_job_ids)
  def invocation_allowed_workflow_ids = run? ? [ workflow.id ] : (chat? ? [] : allowed_workflow_ids)
  def invocation_allowed_run_ids = run? ? [ run.id ] : (chat? ? [] : allowed_run_ids)
  def invocation_allowed_chat_session_ids = run? ? [] : (chat? ? [ chat_session.id ] : allowed_chat_session_ids)

  def granted_capabilities
    resolve_grants unless @granted_capabilities
    @granted_capabilities
  end

  def capability_scopes
    resolve_grants unless @capability_scopes
    @capability_scopes
  end

  def resolve_grants
    rows = @grant_source.call
    @granted_capabilities = rows.map { |capability, _scope| capability.to_s }.freeze
    @capability_scopes = rows.to_h.stringify_keys.freeze
  end
  private :resolve_grants

  def self.from_run(run)
    role = role_for_run(run)
    contributed = run_context_attributes(run, role)
    new(
      surface:                :run,
      role:                   role,
      user:                   run.job.user,
      repository:             run.job.repository,
      job:                    run.job,
      workflow:               run.workflow,
      run:                    run,
      allowed_memory_scopes:  [ "repository" ],
      allowed_repository_ids: [ run.job.repository_id ].compact,
      allowed_job_ids:        [ run.job_id ],
      allowed_workflow_ids:   [ run.workflow_id ],
      allowed_run_ids:        [ run.id ],
      allowed_chat_session_ids: [],
      interactive: false,
      **contributed
    )
  end

  def self.from_chat_session(chat_session, evaluator: false, agent_actor: nil, permission_authorization: nil)
    coworker = coworker_actor(agent_actor) || coworker_for_chat(chat_session)
    grant_rows = lambda do
      next [] unless coworker

      coworker.permission_rules.entries.filter_map do |entry|
        [ entry[:capability], entry[:scope] ] unless entry[:approval_policy] == "off"
      end
    end
    new(
      surface:                :chat,
      role:                   evaluator ? AgentRole::CHAT_EVALUATOR : role_for_chat(chat_session, coworker:),
      user:                   chat_session.user,
      repository:             chat_session.repository,
      chat_session:           chat_session,
      # What this surface permits, not what the memory store defines: a chat
      # may write cross-repository facts, a workflow run may not.
      allowed_memory_scopes:  coworker ? %w[ global repository instance ] : %w[ global repository ],
      allowed_repository_ids: chat_session.attached_repositories.ids,
      allowed_chat_session_ids: coworker ? -> { coworker.readable_chat_session_ids } : nil,
      granted_capabilities: grant_rows,
      capability_scopes: {},
      interactive: interactive_turn?(chat_session),
      agent_actor: coworker,
      permission_authorization:
    )
  end

  def self.for_macos_worker_update
    new(
      surface: :macos_worker,
      role: "macos_worker_update",
      user: nil
    )
  end

  # Build from a raw MCP server_context hash. Supports both run-sidecar
  # shape ({ run_id: }) and chat-sidecar shape ({ chat_session: }).
  def self.from_server_context(server_context)
    if server_context.key?(:run)
      from_run(server_context[:run])
    elsif server_context.key?(:chat_session)
      from_chat_session(
        server_context[:chat_session],
        evaluator: server_context[:evaluator] == true,
        agent_actor: server_context[:agent_actor],
        permission_authorization: server_context[:permission_authorization]
      )
    else
      Mcp::Tools.with_database_connection do
        from_run(Run.find(server_context.fetch(:run_id)))
      end
    end
  end

  def run?
    surface == :run
  end

  def chat?
    surface == :chat
  end

  def permission_authorized_for?(tool_name:, descriptor:, arguments:)
    return false unless permission_authorization["tool_name"] == tool_name

    expected = permission_authorization["invocation_fingerprint"].to_s
    actual = Permissions::InvocationFingerprint.call(descriptor:, arguments:)
    expected.bytesize == actual.bytesize && ActiveSupport::SecurityUtils.secure_compare(expected, actual)
  end

  def macos_worker?
    surface == :macos_worker
  end

  private_class_method def self.role_for_run(run)
    AgentRole.for_step_kind(run.step&.kind)
  end

  private_class_method def self.role_for_chat(chat_session, coworker: coworker_for_chat(chat_session))
    if coworker
      AgentRole::COWORKER_CHAT
    elsif chat_session.coding?
      AgentRole::CHAT_CODING
    elsif chat_session.mode == "local"
      AgentRole::CHAT_LOCAL
    else
      AgentRole::CHAT_PLANNER
    end
  end

  private_class_method def self.coworker_for_chat(chat_session)
    if chat_session.class.respond_to?(:reflect_on_association) && chat_session.class.reflect_on_association(:coworker_chat)
      linked = chat_session.association(:coworker_chat).reader&.coworker
      return linked if linked.respond_to?(:kind) && linked.kind == "coworker"
    end
    return unless chat_session.respond_to?(:coworker)

    coworker_actor(chat_session.coworker)
  end

  private_class_method def self.coworker_actor(actor)
    actor if actor.respond_to?(:kind) && actor.kind == "coworker"
  end

  private_class_method def self.run_context_attributes(run, role)
    Syrus::Plugin::Toolkit.run_context_attributes(run:, role:).each_with_object({}) do |contributed, attributes|
      contributed = contributed.to_h.symbolize_keys
      duplicate = attributes.keys & contributed.keys
      raise ArgumentError, "duplicate MCP run context attributes: #{duplicate.join(', ')}" if duplicate.any?

      attributes.merge!(contributed)
    end
  end

  private_class_method def self.interactive_turn?(chat_session)
    return false unless chat_session.respond_to?(:current_turn_message_id)

    message_id = chat_session.current_turn_message_id
    message_id.present? && chat_session.messages.where(id: message_id, role: "user").exists?
  end
end
