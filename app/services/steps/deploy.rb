module Steps
  # Runs the repository's `.syrus.yml` `deploy.run` command in the
  # workspace. Follows Prepare#run_shell's idiom (streamed output,
  # buffered JobLog chunks, per-command timeout, `kind:` tag on the
  # ProcessRunner call) but, unlike Prepare, there is no auto-detected
  # fallback for a deploy command: a missing/unparsable `.syrus.yml`, an
  # absent `deploy:` block, or a failing command are all hard failures —
  # any configured deploy failure is real, so it always raises StepFailed.
  class Deploy < Base
    DEFAULT_TIMEOUT = SyrusYml::DEFAULT_DEPLOY_TIMEOUT_MINUTES.minutes.to_i
    OUTPUT_TAIL_BYTES = 8.kilobytes

    def call
      workspace.setup
      config = deploy_config
      command = config.run

      log("[deploy] $ #{command}")
      with_leased_credentials(config.credentials) do |leased_env, secrets|
        run_shell(command, timeout: config.timeout_minutes.minutes.to_i, leased_env: leased_env, secrets: secrets)
      end
      log("[deploy] deploy command completed successfully")
    end

    private

    def deploy_config
      unless workspace.path.join(SyrusYml::CONFIG_FILE).exist?
        raise StepFailed, "no .syrus.yml found in workspace — deploy.run is not configured"
      end

      config = SyrusYml.load_repo(workspace.path).deploy
      raise StepFailed, "no deploy.run command configured in .syrus.yml" if config.blank?

      config
    rescue SyrusYml::ParseError => e
      raise StepFailed, ".syrus.yml could not be parsed: #{e.message}"
    end

    # `bash -c` so quoting / pipelines / && in the command work. cwd =
    # workspace path. Env scrubbed via Prepare.prep_env_forward +
    # unsetenv_others. Streams stdout+stderr (popen2e merges them) into
    # JobLog one buffered chunk at a time so the operator can watch the
    # deploy live. Hard timeout via a watcher thread that SIGTERMs the
    # process tree if it exceeds the budget.
    #
    # Leased credential values (`deploy.credentials`) are scrubbed from the
    # streamed log, the output tail and everything derived from it. The
    # scrubbing happens on the whole buffered text / tail rather than per
    # chunk, so a value split across two reads is still caught.
    def run_shell(cmd, timeout: DEFAULT_TIMEOUT, leased_env: {}, secrets: [])
      redactor = ->(text) { redact(text, secrets) }
      hold = [ secrets.map { |secret| secret.to_s.length }.max.to_i - 1, 0 ].max
      buffer = new_log_buffer
      tail = +""
      result = ProcessRunner.new(
        env: env.merge(leased_env),
        command: [ "bash", "-c", cmd ],
        mounts: ProcessRunner.mounts(workspace.path),
        network: "agent",
        timeout: timeout,
        kind: "deploy",
        run: run,
        workflow: workflow,
        on_output_chunk: ->(chunk) {
          append_output_tail(tail, chunk, max_bytes: OUTPUT_TAIL_BYTES)
          tail.replace(redactor.call(tail)) if secrets.any?
          stream_buffered_chunk(buffer, chunk, redactor, hold: hold)
        }
      ).run
      flush_log_buffer(buffer, redactor)
      # Subscribers run a tool with the command's env; give them the
      # unleased one so secrets never leave this step.
      publish_command_completed!(step_kind: "deploy", label: cmd)

      return if result.success? && !result.timed_out

      failure = deploy_failure_payload(cmd, result, redactor.call(tail), timeout)
      record_deploy_failure!(failure)
      raise StepFailed, deploy_failure_message(failure)
    end

    def deploy_failure_payload(cmd, result, tail, timeout)
      {
        "command" => cmd,
        "workdir" => workspace.path.to_s,
        "exit_status" => result.exit_status,
        "timed_out" => result.timed_out?,
        "timeout_s" => timeout,
        "stopped" => result.stopped?,
        "operator_killed" => result.operator_killed?,
        "aliveness_failed" => result.aliveness_failed?,
        "duration_s" => result.duration_s&.round(2),
        "output_tail" => compact_output_tail(tail)
      }
    end

    def record_deploy_failure!(failure)
      step.update!(details: (step.details || {}).merge("deploy_failure" => failure))
      workflow.set_artifact!("deploy_failure", failure)
      log("[deploy] failure: #{deploy_failure_message(failure)}")
    end

    def deploy_failure_message(failure)
      status = if failure["timed_out"]
        "timed out after #{failure["timeout_s"] || DEFAULT_TIMEOUT}s"
      elsif failure["operator_killed"]
        "operator killed"
      elsif failure["stopped"]
        "stopped"
      elsif failure["aliveness_failed"]
        "process disappeared"
      else
        "exit #{failure["exit_status"] || "unknown"}"
      end

      message = "deploy command failed (#{status}) in #{failure["workdir"]}: #{failure["command"]}"
      tail = failure["output_tail"].to_s
      return message if tail.blank?

      "#{message}\nOutput tail:\n#{tail}"
    end

    def new_log_buffer
      { content: +"", last_flush: Time.current }
    end

    def stream_buffered_chunk(buffer, chunk, redactor = nil, hold: 0)
      buffer[:content] << chunk
      flush_log_buffer(buffer, redactor, hold: hold) if buffer[:content].bytesize >= LOG_FLUSH_MAX_BUF
    end

    # `hold` keeps that many trailing characters (after redaction) in the
    # buffer instead of logging them, so a secret split across two flushes
    # is still whole when the next flush redacts it. The final flush uses
    # hold: 0.
    def flush_log_buffer(buffer, redactor = nil, hold: 0)
      return if buffer[:content].empty?

      text = redactor ? redactor.call(buffer[:content]) : buffer[:content].dup
      kept = hold.positive? && text.length > hold ? text[-hold..] : +""
      emit = hold.positive? ? text[0, text.length - kept.length] : text
      log(emit.chomp, kind: "system") unless emit.empty?
      buffer[:content].replace(kept)
      buffer[:last_flush] = Time.current
    end

    # Leases `deploy.credentials` through the plugin that provides
    # `credential_leases` on the :step_environment point and yields the env
    # for the deploy command plus the exact secret values to scrub. Nothing
    # is leased when none are declared. A denied or unknown credential fails
    # the step with the broker's reason; no secret is ever in that message.
    def with_leased_credentials(requirements)
      return yield({}, []) if requirements.blank?

      provider = Syrus::PluginRegistry.providers_for(:step_environment).find { |candidate| candidate.respond_to?(:with_credentials) }
      if provider.nil?
        raise StepFailed, "deploy.credentials is configured but no enabled plugin provides credential leases (enable the Credential Store plugin)"
      end

      # The deploy command runs inside the lease block, so anything it raises
      # is carried out and re-raised after release: only the provider's own
      # failures should count against the plugin boundary (and StepFailed
      # raised here would be rewrapped by the broker's redaction guard).
      carried = nil
      result = Syrus::PluginInvocation.call(
        extension_point: :step_environment, provider: provider, operation: :with_credentials
      ) do
        provider.with_credentials(requirements: requirements, run: run) do |leased_env, secrets|
          yield(leased_env, secrets)
        rescue StandardError => e
          carried = e
        end
      end
      raise carried if carried

      if result.is_a?(Syrus::PluginInvocation::Failed)
        detail = result.message.presence || "credential lease unavailable (#{result.reason})"
        raise StepFailed, "deploy credential lease failed: #{detail}"
      end
    end

    def redact(text, secrets)
      return text if secrets.blank?

      secrets.reject { |secret| secret.to_s.empty? }.sort_by { |secret| -secret.bytesize }.reduce(text.to_s) do |scrubbed, secret|
        scrubbed.gsub(secret, "[credential redacted]")
      end
    end

    def env
      ProcessRunner.forwarded_env(Prepare.prep_env_forward, extra: workspace_dependency_env)
    end
  end
end
