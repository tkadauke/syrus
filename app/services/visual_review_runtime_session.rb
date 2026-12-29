class VisualReviewRuntimeSession
  class Protocol
    def self.for(provider_key)
      { "cli_tui" => CliTui }.fetch(provider_key.to_s, self)
    end

    def validate!(_capabilities, provider_key:)
      true
    end
  end

  class CliTui < Protocol
    REQUIRED = {
      "input" => %w[keyboard stdin pointer resize],
      "inspect" => %w[screen],
      "artifacts" => %w[screenshots]
    }.freeze

    def validate!(capabilities, provider_key:)
      missing = REQUIRED.flat_map do |dimension, values|
        advertised = Array(capabilities[dimension] || capabilities[dimension.to_sym]).map(&:to_s)
        values.reject { |value| advertised.include?(value) }.map { |value| "#{dimension}:#{value}" }
      end
      return true if missing.empty?

      raise RuntimeSessionProviders::ConfigurationError,
            "visual_review target provider #{provider_key.inspect} is missing required capabilities: #{missing.join(', ')}; " \
            "enable a provider that advertises semantic screen inspection, terminal input, resize, and screenshot evidence"
    end
  end

  attr_reader :runtime_session

  def initialize(run:, target:)
    @run = run
    @target = target
  end

  def start!
    provider_class = RuntimeSessionProviders.for(target.provider)
    options = start_options
    capabilities = provider_class.capabilities(run.job.repository, options).to_h
    Protocol.for(provider_class.provider_key).new.validate!(capabilities, provider_key: provider_class.provider_key)
    @runtime_session = RuntimeSession.create!(
      repository: run.job.repository,
      job: run.job,
      workflow: run.workflow,
      run: run,
      workspace_ref: target.workspace_path,
      provider_key: provider_class.provider_key,
      display_name: target.name.presence || provider_class.display_name,
      capabilities: capabilities,
      primary: !run.runtime_sessions.active.exists?,
      state: "starting",
      metadata: { "visual_review_target" => target.to_h }
    )

    options = RuntimeRelay.assign_relay_worker!(runtime_session, provider_class, run.job.repository, options)
    provider = provider_class.new
    result = provider.start_session(target.workspace_path, options.merge(runtime_session: runtime_session))
    unless mark_running!(result)
      provider.stop_session(runtime_session.id)
      raise RuntimeSessionProviders::ConfigurationError, "the owning Job became terminal during Runtime startup"
    end
    provider_call!(provider.build_or_reload(runtime_session.id, target.build), "build") if target.build.present?
    provider_call!(provider.launch(runtime_session.id, target.launch), "launch") if target.launch.present?
    runtime_session
  rescue StandardError => e
    mark_failed!(e) if runtime_session
    raise
  end

  # The session is Job-owned: RuntimeSessions::JobCleanup stops it once the
  # Job is terminal, possibly while the provider was starting. Under the row
  # lock, re-read the session and the Job; a terminal Job means the cleanup
  # has run or will, so the caller stops the resource it just started instead
  # of reporting it running over the cleanup's record (formal/SyrusModel/
  # RuntimeJobCleanup.lean).
  def mark_running!(result)
    runtime_session.with_lock do
      runtime_session.reload(lock: true)
      return false if run.job.reload(lock: true).state.in?(Job::TERMINAL_STATES)

      runtime_session.update!(state: "running", metadata: runtime_session.metadata.merge(result.to_h.deep_stringify_keys))
      true
    end
  end

  # A session a cleanup already stopped stays stopped.
  def mark_failed!(error)
    runtime_session.with_lock do
      runtime_session.reload(lock: true)
      next if runtime_session.stopped?

      runtime_session.update!(state: "failed", last_error: "#{error.class}: #{error.message}")
    end
  end

  def start_required?
    RuntimeSessionProviders.for(target.provider).visual_review_start_required?
  end

  def stop!
    return unless runtime_session&.persisted?

    if runtime_session.stopped?
      RuntimeControlLease.revoke_for_stop!(runtime_session: runtime_session)
    else
      runtime_session.update!(state: "stopping") unless runtime_session.failed?
      RuntimeSessionProviders.for(runtime_session.provider_key).new.stop_session(runtime_session.id)
      runtime_session.with_lock do
        runtime_session.update!(state: "stopped")
        RuntimeControlLease.revoke_for_stop!(runtime_session: runtime_session)
      end
    end
  rescue StandardError => e
    runtime_session&.update!(state: "failed", last_error: "#{e.class}: #{e.message}")
    Rails.logger.error("[VisualReviewRuntimeSession] teardown failed for session #{runtime_session&.id}: #{e.class}: #{e.message}")
  end

  private

  attr_reader :run, :target

  def start_options
    dimensions = target.dimensions.to_h
    {
      run: run,
      workflow: run.workflow,
      user: run.user,
      workspace_path: target.workspace_path,
      columns: dimensions["columns"] || dimensions["cols"],
      rows: dimensions["rows"],
      width: dimensions["width"],
      height: dimensions["height"]
    }.compact
  end

  def provider_call!(result, operation)
    error = result.to_h[:error] || result.to_h["error"]
    return result if error.blank?

    raise "runtime #{operation} failed: #{provider_failure_message(result.to_h, error)}"
  end

  # Tool-backed providers (the browser) report `error: true` with the reason
  # in MCP-style `content` text, not in `message` -- and a bare `error: true`
  # made every visual-review launch failure read "runtime launch failed: true".
  def provider_failure_message(result, error)
    message = result[:message] || result["message"]
    return message if message.present?

    text = Array(result[:content] || result["content"]).filter_map do |item|
      item.respond_to?(:to_h) ? (item.to_h[:text] || item.to_h["text"]) : item.to_s
    end.join(" ").squish
    return text.truncate(1_000) if text.present?

    error == true ? "the provider reported an error without details" : error.to_s
  end
end
