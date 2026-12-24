# Short-lived signed context envelope for MCP tool dispatch under the
# persistent MCP sidecar daemon (PersistentMcpDaemon).
#
# Stdio-mode sidecars (Mcp::Sidecar, bin/syrus-mcp-sidecar,
# bin/syrus-chat-sidecar) get a fresh subprocess per run or chat turn, so
# per-invocation identifiers travel as that subprocess's argv/ENV
# (SYRUS_RUN_ID via --run-id, SYRUS_CHAT_SESSION_ID,
# SYRUS_CHAT_SCOPED_EVENT_ID, ...) -- safe because nothing else shares that
# process. The persistent daemon is one process serving many concurrent
# runs/chats, so ENV (and any daemon-wide "current run"/"current chat"
# attribute) is shared, mutable state that would leak between concurrent
# invocations. #issue_for_run / #issue_for_chat mint a signed, expiring
# token carrying exactly the identifiers stdio mode reads from ENV; #resolve
# verifies it per dispatch and reconstructs the same McpToolContext
# (McpToolContext.from_run / .from_chat_session) stdio mode builds, so tool
# availability stays governed by the existing McpToolPolicy either way.
# Run tokens remain valid past their timestamp only while the referenced Run is
# active; once the Run reaches a terminal state, replay is rejected as expired.
class McpInvocationContext
  MESSAGE_VERIFIER_PURPOSE = :mcp_invocation
  APP_API_AUDIENCE = "app_api".freeze
  DEFAULT_EXPIRES_IN = 5.minutes
  VERSION = 1

  REQUIRED_KEYS = %w[v surface worker_id iat exp].freeze
  MACOS_WORKER_UPDATE_PATHS = %w[
    /api/v1/app/admin/macos_worker_update
    /api/v1/app/admin/macos_worker_update/report
    /api/v1/app/admin/macos_worker_update/artifact
  ].freeze
  SURFACES = %w[run chat macos_worker].freeze

  class InvalidContext < StandardError; end
  class Malformed < InvalidContext; end
  class Expired < InvalidContext; end

  # Artifact key recording that a tool call authenticated with this Run's token
  # was rejected because the Run had already ended. The step relaying the
  # agent's terminal error reads it to declare run_invocation_ended.
  ENDED_REJECTION_ARTIFACT = "invocation_rejected_after_end".freeze

  def self.rejected_after_end?(run)
    run.reload.artifacts.to_h[ENDED_REJECTION_ARTIFACT].present?
  end

  def self.record_rejected_after_end!(run)
    run.with_lock do
      artifacts = run.artifacts.to_h
      next if artifacts[ENDED_REJECTION_ARTIFACT].present?

      run.update_columns(artifacts: artifacts.merge(ENDED_REJECTION_ARTIFACT => Time.current.utc.iso8601))
    end
  end
  class WrongWorker < InvalidContext; end
  class Unauthorized < InvalidContext; end
  class TurnEnded < InvalidContext; end

  Resolved = Struct.new(
    :tool_context, :surface, :tier, :provider,
    :current_message_id, :scoped_event_id, :evaluator_session_id,
    keyword_init: true
  )

  class << self
    def issue_for_run(run, worker_id:, provider: nil, expires_in: DEFAULT_EXPIRES_IN)
      issue(
        surface: "run",
        worker_id: worker_id,
        expires_in: expires_in,
        payload: {
          "run_id" => run.id,
          "job_id" => run.job_id,
          "provider" => provider
        }
      )
    end

    def issue_for_app_run(run, provider: nil, expires_in: DEFAULT_EXPIRES_IN)
      issue(
        surface: "run",
        worker_id: APP_API_AUDIENCE,
        expires_in: expires_in,
        payload: {
          "run_id" => run.id,
          "job_id" => run.job_id,
          "provider" => provider,
          "aud" => APP_API_AUDIENCE
        }
      )
    end

    def issue_for_chat(chat_session, worker_id:, current_message: nil, tier: "essential",
                        evaluator: false, scoped_event_id: nil, evaluator_session_id: nil,
                        provider: nil, expires_in: DEFAULT_EXPIRES_IN)
      issue(
        surface: "chat",
        worker_id: worker_id,
        expires_in: expires_in,
        payload: {
          "chat_session_id" => chat_session.id,
          "current_message_id" => current_message&.id,
          "tier" => tier.to_s,
          "evaluator" => evaluator ? true : false,
          "scoped_event_id" => scoped_event_id,
          "evaluator_session_id" => evaluator_session_id,
          "provider" => provider
        }
      )
    end

    def issue_for_app_chat(chat_session, current_message: nil, tier: "essential",
                           evaluator: false, scoped_event_id: nil, evaluator_session_id: nil,
                           provider: nil, expires_in: DEFAULT_EXPIRES_IN)
      issue(
        surface: "chat",
        worker_id: APP_API_AUDIENCE,
        expires_in: expires_in,
        payload: {
          "chat_session_id" => chat_session.id,
          "current_message_id" => current_message&.id,
          "tier" => tier.to_s,
          "evaluator" => evaluator ? true : false,
          "scoped_event_id" => scoped_event_id,
          "evaluator_session_id" => evaluator_session_id,
          "provider" => provider,
          "aud" => APP_API_AUDIENCE
        }
      )
    end

    def issue_for_app_macos_worker(expires_in: 30.days)
      issue(
        surface: "macos_worker",
        worker_id: APP_API_AUDIENCE,
        expires_in: expires_in,
        payload: {
          "aud" => APP_API_AUDIENCE,
          "allowed_paths" => MACOS_WORKER_UPDATE_PATHS
        }
      )
    end

    # Verifies and reconstructs a Resolved context for `token`, scoped to the
    # daemon instance identified by `worker_id` (PersistentMcpDaemon#identity's
    # worker_id). Raises a specific InvalidContext subclass -- and logs the
    # rejection -- for every way a token can fail to authorize a dispatch:
    # signature/shape (Malformed), past its expiry (Expired), minted for a
    # different worker (WrongWorker), or naming a run/chat that no longer
    # exists or no longer matches the token's claims (Unauthorized).
    def resolve(token, worker_id:)
      payload = decode(token)
      validate_worker!(payload, worker_id)
      build_resolved(payload)
    rescue InvalidContext => e
      log_rejection(e, worker_id: worker_id)
      raise
    end

    def resolve_for_app_api(token)
      payload = decode(token)
      unless payload["aud"] == APP_API_AUDIENCE
        raise Malformed, "invocation token is not valid for app API authentication"
      end

      build_resolved(payload)
    rescue InvalidContext => e
      log_rejection(e, worker_id: APP_API_AUDIENCE)
      raise
    end

    private

    def issue(surface:, worker_id:, expires_in:, payload:)
      now = Time.current
      full_payload = {
        "v" => VERSION,
        "surface" => surface,
        "worker_id" => worker_id,
        "iat" => now.to_i,
        "exp" => (now + expires_in).to_i
      }.merge(payload.compact)

      verifier.generate(full_payload)
    end

    def decode(token)
      raise Malformed, "blank invocation token" if token.blank?

      payload = verifier.verify(token)
      raise Malformed, "invocation token payload is not a Hash" unless payload.is_a?(Hash)
      raise Malformed, "invocation token missing required fields" unless REQUIRED_KEYS.all? { |key| payload.key?(key) }
      raise Malformed, "unknown invocation token surface #{payload['surface'].inspect}" unless SURFACES.include?(payload["surface"])

      payload
    rescue ActiveSupport::MessageVerifier::InvalidSignature
      raise Malformed, "invocation token failed signature verification"
    end

    def validate_expiry!(payload)
      raise Expired, "invocation token expired at #{Time.at(payload['exp'].to_i).utc}" if Time.current.to_i > payload["exp"].to_i
    end

    def validate_worker!(payload, worker_id)
      return if payload["worker_id"] == worker_id

      raise WrongWorker, "invocation token issued for worker #{payload['worker_id'].inspect}, dispatched on #{worker_id.inspect}"
    end

    def build_resolved(payload)
      case payload["surface"]
      when "run"  then build_resolved_for_run(payload)
      when "chat" then build_resolved_for_chat(payload)
      when "macos_worker" then build_resolved_for_macos_worker(payload)
      end
    end

    def build_resolved_for_macos_worker(payload)
      validate_expiry!(payload)

      Resolved.new(
        tool_context: McpToolContext.for_macos_worker_update,
        surface: :macos_worker
      )
    end

    def build_resolved_for_run(payload)
      run = Mcp::Tools.with_database_connection do
        Run.includes(:step, job: :repository).find_by(id: payload["run_id"])
      end
      raise Unauthorized, "run #{payload['run_id']} not found" unless run
      raise Unauthorized, "invocation token job_id does not match run #{run.id}'s job" if payload["job_id"] && run.job_id != payload["job_id"]
      validate_run_expiry!(payload, run)

      Resolved.new(
        tool_context: McpToolContext.from_run(run),
        surface: :run,
        provider: payload["provider"]
      )
    end

    def build_resolved_for_chat(payload)
      validate_expiry!(payload)

      chat_session = Mcp::Tools.with_database_connection do
        ChatSession.find_by(id: payload["chat_session_id"])
      end
      raise Unauthorized, "chat session #{payload['chat_session_id']} not found" unless chat_session
      validate_chat_turn_active!(payload, chat_session)

      Resolved.new(
        tool_context: McpToolContext.from_chat_session(chat_session, evaluator: payload["evaluator"] == true),
        surface: :chat,
        tier: payload["tier"],
        provider: payload["provider"],
        current_message_id: payload["current_message_id"],
        scoped_event_id: payload["scoped_event_id"],
        evaluator_session_id: payload["evaluator_session_id"]
      )
    end

    def validate_chat_turn_active!(payload, chat_session)
      current_message_id = payload["current_message_id"]
      return if current_message_id.blank?

      active_message_id = active_chat_turn_message_id(chat_session)
      return if active_message_id == current_message_id

      raise TurnEnded, "chat turn for message #{current_message_id} is no longer active"
    end

    def active_chat_turn_message_id(chat_session)
      # The turn records the message it is running for, which is authoritative:
      # a turn can be started by a non-user message (a proposal confirmation,
      # say), and such a turn's own token used to be rejected because the
      # fallback below can only ever name a `user` message.
      recorded = chat_session.current_turn_message_id
      return recorded if recorded.present?

      # Turns already in flight when this shipped have nothing recorded, so
      # keep inferring for them rather than failing every one of their tokens.
      return unless chat_session.turn_in_flight? || chat_session.agent_busy?

      chat_session.messages.active.where(role: "user").order(:created_at, :id).last&.id
    end

    def validate_run_expiry!(payload, run)
      if run.terminal?
        finished_at = run.finished_at&.utc || Time.current.utc
        record_rejected_after_end!(run)
        raise Expired, "invocation token run #{run.id} ended at #{finished_at}"
      end

      validate_expiry!(payload)
    rescue Expired
      raise unless run_active?(run)
    end

    def run_active?(run)
      Run::ACTIVE_STATES.include?(run.state)
    end

    def log_rejection(error, worker_id:)
      Rails.logger.warn("[McpInvocationContext] rejected worker_id=#{worker_id.inspect} reason=#{error.class.name.demodulize} #{error.message}")
    end

    def verifier
      Rails.application.message_verifier(MESSAGE_VERIFIER_PURPOSE)
    end
  end
end
