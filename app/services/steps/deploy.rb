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

    CREDENTIAL_DIR = ".syrus/deploy-credentials".freeze
    MIN_SCRUBBED_SECRET_LENGTH = 4

    def call
      workspace.setup
      config = deploy_config
      @config = config
      @plan = config.plan
      command = config.run
      @timeout = timeout_seconds

      log("[deploy] $ #{command}")
      with_plan_credentials do |credential_env|
        run_shell(command, credential_env)
      end
      log("[deploy] deploy command completed successfully")
      collect_outputs!
    end

    private

    attr_reader :plan

    # A typed deploy declares its own budget (a cold Release archive outlasts
    # the default); an untyped deploy keeps the fixed default.
    def timeout_seconds
      minutes = plan&.timeout_minutes
      return minutes.to_i.minutes.to_i if minutes.to_i.positive?

      @config.timeout_minutes.to_i.minutes.to_i
    end

    # Resolves each credential-store handle the plan names through the
    # `deploy_credential` capability as this Run, so the lease is authorized
    # and audited. Secrets live in memory (env delivery) or in a 0600 file
    # under the workspace that is removed afterwards (file delivery); they are
    # scrubbed from the streamed output and never written to the plan,
    # `.syrus.yml`, the Job log or artifacts.
    def with_plan_credentials
      env = {}
      @secrets = []
      files = []
      (plan&.credentials || {}).each do |variable, entry|
        secret = resolve_credential!(variable, entry.fetch("handle"))
        @secrets << secret
        if entry["delivery"] == "file"
          path = write_credential_file(variable, secret)
          files << path
          env[variable] = path.to_s
        else
          env[variable] = secret
        end
      end
      yield env
    ensure
      files&.each { |path| FileUtils.rm_f(path) }
      @secrets = []
    end

    def resolve_credential!(variable, handle)
      secret = Syrus::Plugin::Dispatch.call(
        :ecosystem, :deploy_credential,
        Syrus::Plugin::Context::DeployCredentialContext.new(run: run, handle: handle,
          purpose: "typed deploy #{config_type}: #{variable}")
      )
      return secret.to_s if secret.present?

      raise StepFailed, "deploy credential #{variable}: no enabled credential provider resolved #{handle.inspect}. " \
        "Check the handle, that the credential is usable by this repository, and that it allows the credential.exec tool"
    rescue Syrus::Plugin::Dispatch::ValidationError => e
      raise StepFailed, "deploy credential #{variable}: #{e.message}"
    end

    def config_type = plan&.label || "deploy"

    def write_credential_file(variable, secret)
      dir = workspace.path.join(CREDENTIAL_DIR)
      FileUtils.mkdir_p(dir)
      File.chmod(0o700, dir)
      path = dir.join(variable.downcase.gsub(/[^a-z0-9_]/, "_"))
      File.open(path, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { |file| file.write(secret) }
      path
    end

    def scrub(chunk)
      @secrets.to_a.reduce(chunk) do |text, secret|
        secret.length >= MIN_SCRUBBED_SECRET_LENGTH ? text.gsub(secret, "[credential redacted]") : text
      end
    end

    # Reads each file the plan declares as an output (paths are relative to the
    # workspace and may not escape it), records them as the workflow's
    # `deploy_outputs` artifact, and surfaces the first URL-shaped value. A
    # missing file is logged, not fatal: the commands already succeeded.
    def collect_outputs!
      return if plan.nil? || plan.outputs.empty?

      root = workspace.path.expand_path
      outputs = plan.outputs.each_with_object({}) do |(name, relative), collected|
        path = root.join(relative).expand_path
        unless path.to_s.start_with?("#{root}/") && path.file?
          log("[deploy] output #{name}: #{relative} was not produced", kind: "system")
          next
        end

        value = path.read.strip
        collected[name] = value unless value.empty?
      end
      return if outputs.empty?

      workflow.set_artifact!("deploy_outputs", outputs)
      outputs.each { |name, value| log("[deploy] output #{name}: #{value}", kind: "system") }
    end

    # What a script may learn about the deploy it runs in, and what the
    # previous successful deploy of the repository recorded, so a typed deploy
    # can remember state (a channel key) without any per-repository storage.
    def deploy_context_env
      previous = previous_deploy
      env = {
        "SYRUS_DEPLOY_BRANCH" => repository.default_branch,
        "SYRUS_DEPLOY_CI_URL" => deploy_ci_url,
        "SYRUS_DEPLOY_SHA" => workflow.artifact("deploy_sha"),
        "SYRUS_DEPLOY_PREVIOUS_SHA" => previous&.artifact("deploy_sha")
      }
      (previous&.artifact("deploy_outputs") || {}).each do |name, value|
        env["SYRUS_DEPLOY_PREVIOUS_OUTPUT_#{name.to_s.upcase.gsub(/[^A-Z0-9]/, '_')}"] = value.to_s
      end
      env.compact
    end

    def previous_deploy
      Workflow.joins(:job)
        .where(trigger_kind: "deploy", state: "succeeded", jobs: { repository_id: repository.id })
        .where.not(id: workflow.id)
        .reorder(finished_at: :desc, id: :desc)
        .first
    end

    def deploy_ci_url
      base = Rails.application.routes.url_helpers.job_url(job, host: ENV.fetch("SYRUS_APP_HOST", "localhost"))
      "#{base}?tab=workflows#workflow-#{workflow.id}"
    rescue StandardError
      nil
    end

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
    def run_shell(cmd, credential_env = {})
      buffer = new_log_buffer
      tail = +""
      result = ProcessRunner.new(
        env: env.merge(credential_env),
        command: [ "bash", "-c", cmd ],
        mounts: ProcessRunner.mounts(workspace.path),
        network: "agent",
        timeout: @timeout,
        kind: "deploy",
        run: run,
        workflow: workflow,
        on_output_chunk: ->(chunk) {
          chunk = scrub(chunk)
          append_output_tail(tail, chunk, max_bytes: OUTPUT_TAIL_BYTES)
          stream_buffered_chunk(buffer, chunk)
        }
      ).run
      flush_log_buffer(buffer)
      publish_command_completed!(step_kind: "deploy", label: cmd)

      return if result.success? && !result.timed_out

      failure = deploy_failure_payload(cmd, result, tail)
      record_deploy_failure!(failure)
      raise StepFailed, deploy_failure_message(failure)
    end

    def deploy_failure_payload(cmd, result, tail)
      {
        "command" => cmd,
        "workdir" => workspace.path.to_s,
        "exit_status" => result.exit_status,
        "timed_out" => result.timed_out?,
        "timeout_s" => @timeout,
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
        "timed out after #{@timeout}s"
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

    def stream_buffered_chunk(buffer, chunk)
      buffer[:content] << chunk
      flush_log_buffer(buffer) if buffer[:content].bytesize >= LOG_FLUSH_MAX_BUF
    end

    def flush_log_buffer(buffer)
      return if buffer[:content].empty?

      log(buffer[:content].chomp, kind: "system")
      buffer[:content].clear
      buffer[:last_flush] = Time.current
    end

    def env
      ProcessRunner.forwarded_env(Prepare.prep_env_forward, extra: workspace_dependency_env)
        .merge(plan&.env.to_h.reject { |_name, value| value.to_s.empty? })
        .merge(deploy_context_env)
    end
  end
end
