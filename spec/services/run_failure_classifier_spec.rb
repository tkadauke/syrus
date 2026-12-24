require "rails_helper"

RSpec.describe RunFailureClassifier, :ci_only do
  let(:job) { Factories.job }
  let(:run) { job.initial_run }

  def classification
    described_class.persist!(run.reload)
  end

  def diagnostic(error_class, message, problem_code: nil, problem_provenance: nil)
    run.create_run_diagnostic!(error_class: error_class, error_message: message, problem_code: problem_code,
                               problem_provenance: problem_provenance)
  end

  def process(outcome, kind: "agent", command: "agent")
    SpawnedProcess.create!(
      run: run,
      workflow: run.workflow,
      kind: kind,
      command: command,
      hostname: "worker-1",
      started_at: 5.minutes.ago,
      finished_at: 4.minutes.ago,
      outcome: outcome
    )
  end

  def create_resource_summary!(run:, host_pressure_level:, host_pressure_reasons:)
    summary = run.run_resource_summary || run.build_run_resource_summary
    summary.update!(
      run: run,
      job: run.job,
      workflow: run.workflow,
      step: run.step,
      repository: run.job.repository,
      user: run.user,
      agent_provider: run.agent_provider,
      trigger_kind: run.workflow&.trigger_kind || run.trigger_kind,
      step_kind: run.step&.kind,
      started_at: run.started_at || 5.minutes.ago,
      finished_at: run.finished_at || Time.current,
      host_sample_count: 3,
      host_sample_confidence: "sufficient",
      host_pressure_level: host_pressure_level,
      host_pressure_reasons: host_pressure_reasons,
      process_attribution_method: "none",
      process_attribution_version: RunResourceSummaries::Builder::ProcessAttribution::VERSION,
      process_attribution_confidence: "unknown",
      summary_version: RunResourceSummary::SUMMARY_VERSION
    )
  end

  it "persists a retryable worker_died classification when a run fails without a diagnostic" do
    run.update!(state: "running", agent_outcome: "worker_died")

    expect {
      run.fail!
      run.save!
    }.to change { RunFailureClassification.count }.by(1)

    classification = run.reload.run_failure_classification
    expect(classification.classification).to eq("worker_died")
    expect(classification.retryable).to eq(true)
    expect(classification.classifier_inputs).to include(
      "run_id" => run.id,
      "agent_outcome" => "worker_died"
    )
  end

  it "classifies worker_died under critical host pressure as retryable resource pressure" do
    run.update!(state: "failed", agent_outcome: "worker_died", finished_at: Time.current)
    create_resource_summary!(run: run, host_pressure_level: "critical", host_pressure_reasons: [ "CPU pressure 55.0% >= 50%" ])

    result = classification

    expect(result.classification).to eq("worker_died_under_resource_pressure")
    expect(result.retryable).to eq(true)
    expect(result.classifier_inputs).to include(
      "host_pressure_level" => "critical",
      "host_pressure_reasons" => [ "CPU pressure 55.0% >= 50%" ]
    )
  end

  it "classifies cgroup oom_kill evidence as a process memory limit over host pressure" do
    run.update!(state: "failed", agent_outcome: "worker_died", finished_at: Time.current)
    create_resource_summary!(run: run, host_pressure_level: "critical", host_pressure_reasons: [ "CPU pressure 55.0% >= 50%" ])
    SpawnedProcess.create!(
      run: run,
      workflow: run.workflow,
      kind: "agent",
      command: "agent",
      hostname: "worker-1",
      started_at: 5.minutes.ago,
      finished_at: 4.minutes.ago,
      outcome: "failed",
      resource_attribution: {
        "cgroup" => {
          "state" => "applied",
          "memory_max_bytes" => 268_435_456,
          "memory_events" => { "oom_kill" => 1 }
        }
      }
    )

    result = classification

    expect(result.classification).to eq("process_memory_limit_exceeded")
    expect(result.retryable).to eq(true)
    expect(result.classifier_inputs).to include(
      "spawned_process_cgroup_states" => [ "applied" ],
      "spawned_process_cgroup_oom_kills" => 1
    )
  end

  it "keeps transient source snapshot infrastructure failures retryable" do
    run.update!(state: "failed")
    diagnostic(
      "WorkflowSourceSnapshots::InfrastructureStateError",
      "immutable source checkout failed: network unavailable"
    )

    result = classification

    expect(result.classification).to eq("source_snapshot_metadata_invalid")
    expect(result.retryable).to eq(true)
  end

  it "preserves transient Git transport classification through an immutable checkout wrapper" do
    run.update!(state: "failed")
    diagnostic(
      "WorkflowSourceSnapshots::InfrastructureStateError",
      "immutable source checkout missing ref refs/syrus/source-snapshots/runs/123: " \
      "fatal: Failed to connect to github.com port 443: Could not connect to server"
    )

    expect(classification).to have_attributes(
      classification: "git_transport_transient",
      retryable: true
    )
  end

  it "does not treat a wrapped missing immutable snapshot ref as transient transport" do
    run.update!(state: "failed")
    diagnostic(
      "WorkflowSourceSnapshots::InfrastructureStateError",
      "immutable source checkout missing ref refs/syrus/source-snapshots/runs/123: " \
      "fatal: couldn't find remote ref refs/syrus/source-snapshots/runs/123"
    )

    expect(classification.classification).to eq("source_snapshot_metadata_invalid")
  end

  it "classifies an exhausted deleted base ref fallback as non-retryable" do
    run.update!(state: "failed")
    diagnostic(
      "WorkflowSourceSnapshots::BaseRefUnavailableError",
      "immutable source checkout cannot resolve deleted base ref origin/syrus/deleted-parent"
    )

    result = classification

    expect(result.classification).to eq("source_snapshot_base_ref_unavailable")
    expect(result.retryable).to eq(false)
  end

  it "classifies attachment storage startup failures as retryable storage outages" do
    run.update!(state: "failed")
    diagnostic(
      "JobAttachmentContext::StorageUnavailable",
      "attached file storage is temporarily unavailable while materializing notes.md: Errno::ECONNREFUSED: Connection refused - minio:9000"
    )

    result = classification

    expect(result.classification).to eq("storage_unavailable")
    expect(result.retryable).to eq(true)
  end

  # A rolling deploy drains workers with SIGTERM and spikes CPU/IO across every
  # node at the same time, so it both kills the run and manufactures the
  # "critical" reading that used to downgrade a retryable worker death into a
  # permanent one. Two production Jobs were stranded exactly that way.
  describe "a worker death during a rolling deploy" do
    def rollout!(at:, versions: %w[oldsha1 newsha2])
      versions.each_with_index do |version, index|
        InstanceVersion.create!(
          hostname: "worker-#{index}", role: "worker", version: version,
          started_at: at, last_heartbeat_at: at
        )
      end
    end

    it "stays retryable even when the host reads critical" do
      run.update!(state: "failed", agent_outcome: "worker_died", finished_at: Time.current)
      create_resource_summary!(run: run, host_pressure_level: "critical", host_pressure_reasons: [ "cpu 100.0% >= 98%" ])
      rollout!(at: run.finished_at - 1.minute)

      result = classification

      expect(result.classification).to eq("worker_died")
      expect(result.retryable).to eq(true)
      expect(result.classifier_inputs).to include("deploy_rollover_near_failure" => true)
    end

    # One version running is steady state, however bad the host looks. Keep the
    # clearer resource-pressure label, but bounded retries are still safer than
    # permanently stranding an otherwise valid workflow.
    it "still reports retryable resource pressure when no rollout was in flight" do
      run.update!(state: "failed", agent_outcome: "worker_died", finished_at: Time.current)
      create_resource_summary!(run: run, host_pressure_level: "critical", host_pressure_reasons: [ "cpu 100.0% >= 98%" ])
      rollout!(at: run.finished_at - 1.minute, versions: %w[samesha samesha])

      result = classification

      expect(result.classification).to eq("worker_died_under_resource_pressure")
      expect(result.retryable).to eq(true)
      expect(result.classifier_inputs).to include("deploy_rollover_near_failure" => false)
    end

    it "ignores a rollout that happened well outside the failure window" do
      run.update!(state: "failed", agent_outcome: "worker_died", finished_at: Time.current)
      create_resource_summary!(run: run, host_pressure_level: "critical", host_pressure_reasons: [ "cpu 100.0% >= 98%" ])
      rollout!(at: run.finished_at - 2.hours)

      expect(classification.classification).to eq("worker_died_under_resource_pressure")
    end

    it "classifies worker death during a macOS pool update as rollout-related and retryable" do
      run.workflow.update!(worker_storage_key: "storage-a", worker_hostname: "mac-mini-a")
      run.update!(state: "failed", agent_outcome: "worker_died", finished_at: Time.current)
      create_resource_summary!(run: run, host_pressure_level: "critical", host_pressure_reasons: [ "cpu 100.0% >= 98%" ])
      MacosWorkerDrain.create!(
        worker_storage_key: "storage-a",
        hostname: "mac-mini-a",
        state: "updating",
        drain_started_at: run.finished_at - 2.minutes,
        update_started_at: run.finished_at - 1.minute,
        desired_git_sha: "newsha"
      )

      result = classification

      expect(result.classification).to eq("worker_died")
      expect(result.retryable).to eq(true)
      expect(result.classifier_inputs).to include("macos_worker_update_near_failure" => true)
    end
  end

  it "refreshes resource summaries before classifying a worker_died transition" do
    allow(SyrusVersion).to receive(:hostname).and_return("worker-1")
    run.workflow.update!(worker_hostname: "worker-1")
    WorkerHostHealthSample.create!(
      hostname: "worker-1",
      role: "worker",
      version: "test",
      observed_at: Time.current,
      cpu_used_percent: 95.0,
      cpu_pressure_some: 55.0,
      raw_metrics: {}
    )
    run.update!(state: "running", agent_outcome: "worker_died", started_at: 1.minute.ago)

    run.fail!
    run.save!

    classification = run.reload.run_failure_classification
    expect(classification.classification).to eq("worker_died_under_resource_pressure")
    expect(classification.retryable).to eq(true)
  end

  describe "provenance" do
    it "carries the provenance the failing step's declared Problem recorded" do
      diagnostic("GitRunner::GitError", "boom", problem_code: "git_conflict", problem_provenance: "text_fallback")

      classification = described_class.persist!(run)

      expect(classification.classification).to eq("git_conflict")
      expect(classification.provenance).to eq("text_fallback")
    end

    it "records a declared code as structured" do
      diagnostic("Steps::Base::StepFailed", "boom", problem_code: "timeout", problem_provenance: "structured")

      expect(described_class.persist!(run).provenance).to eq("structured")
    end

    it "does not read a declared code from before provenance existed as structured" do
      diagnostic("Steps::Base::StepFailed", "boom", problem_code: "timeout")

      expect(described_class.persist!(run).provenance).to eq("inferred")
    end

    it "marks a classification worked out from the run's evidence as inferred" do
      diagnostic("Timeout::Error", "execution expired while pushing")

      classification = described_class.persist!(run)

      expect(classification.classification).to eq("timeout")
      expect(classification.provenance).to eq("inferred")
      expect(described_class.classify(run).problem.provenance).to eq("inferred")
    end

    it "copies the declared evidence onto the classification row" do
      diagnostic("Steps::Base::StepFailed", "boom", problem_code: "timeout", problem_provenance: "structured")
      run.run_diagnostic.update!(problem_evidence: { "step" => "grader" })

      expect(described_class.persist!(run.reload).problem_evidence).to eq("step" => "grader")
    end

    it "carries declared evidence when the result is resolved back to a Problem" do
      diagnostic("Steps::Base::StepFailed", "boom", problem_code: "timeout", problem_provenance: "structured")
      run.run_diagnostic.update!(problem_evidence: { "step" => "grader" })

      expect(described_class.classify(run.reload).problem.evidence).to eq(step: "grader")
    end

    it "keeps a declared code when retention has pruned the diagnostic" do
      diagnostic("Steps::Base::StepFailed", "boom", problem_code: "branch_diverged", problem_provenance: "structured")
      record = described_class.persist!(run.reload)
      run.run_diagnostic.destroy!

      again = described_class.persist!(run.reload)

      expect(again.classification).to eq("branch_diverged")
      expect(again.provenance).to eq("structured")
      expect(again.id).to eq(record.id)
    end

    it "still lets a re-declaration replace the row while the diagnostic exists" do
      diagnostic("Steps::Base::StepFailed", "boom", problem_code: "branch_diverged", problem_provenance: "structured")
      described_class.persist!(run.reload)
      run.run_diagnostic.update!(problem_code: "timeout")

      expect(described_class.persist!(run.reload).classification).to eq("timeout")
    end

    it "rejects a provenance outside the registered three" do
      diagnostic("Timeout::Error", "x")
      record = described_class.persist!(run)

      expect(record.update(provenance: "guessed")).to be(false)
      expect(run.run_diagnostic.tap { |d| d.problem_provenance = "guessed" }).not_to be_valid
    end
  end

  it "uses captured diagnostics when classifying exception failures" do
    diagnostic("Timeout::Error", "execution expired while pushing")

    classification = described_class.persist!(run)

    expect(classification.classification).to eq("timeout")
    expect(classification.retryable).to eq(true)
    expect(classification.reason).to include("timed out")
    expect(classification.diagnostic_summary).to include("Timeout::Error")
  end

  it "leaves historical failed runs backward compatible when no classification exists" do
    run.update_columns(state: "failed", finished_at: Time.current)

    expect(run.reload.run_failure_classification).to be_nil
  end

  # Regression: a deterministic native-extension build failure in prepare was
  # retried a dozen times an hour, matched as transient on a backtrace frame
  # and on Syrus's own "after a transient failure" system log line.
  it "does not read a backtrace frame or Syrus's own system log as a transient provider failure" do
    run.update!(state: "failed", agent_provider: "codex")
    diagnostic(
      "Steps::Base::StepFailed",
      "prepare command failed (exit 5): bundle install\n" \
        "An error occurred while installing mysql2 (0.5.7), and Bundler cannot continue.\n" \
        "/opt/ruby/lib/bundler/settings.rb:159:in 'Bundler::Settings#temporary'"
    )
    run.job_logs.create!(sequence: 900, kind: "system",
                         chunk: "landing_queue: deferred landing after a transient failure; the Job keeps its approval")

    expect(classification.classification).not_to eq("provider_transient")
  end

  it "does not read a backtrace frame wrapped across lines as a transient provider failure" do
    run.update!(state: "failed", agent_provider: "codex")
    diagnostic(
      "Steps::Base::StepFailed",
      "prepare command failed (exit 5): bundle install\n" \
        "/opt/ruby/lib/bundler/settings.rb:159:in\n" \
        "'Bundler::Settings#temporary'\n" \
        "An error occurred while installing mysql2 (0.5.7), and Bundler cannot continue."
    )

    expect(classification.classification).not_to eq("provider_transient")
  end

  # Regression: words in the agent's own output ("refusal", "safety") marked
  # a run as a non-retryable provider policy refusal.
  it "does not read a policy refusal from the agent's log text" do
    run.update!(state: "failed", agent_provider: "claude", agent_outcome: "error_max_turns")
    run.job_logs.create!(sequence: 900, kind: "assistant_text",
                         chunk: "The cache enforces eviction refusal without a durable copy, a key safety property.")

    expect(classification.classification).not_to eq("provider_policy_refusal")
  end

  it "classifies the provider's structured policy refusal outcome as non-retryable" do
    run.update!(state: "failed", agent_provider: "claude", agent_outcome: "provider_policy_refusal")

    expect(classification.classification).to eq("provider_policy_refusal")
    expect(classification.retryable).to eq(false)
  end

  it "classifies Claude transient provider failures from result text" do
    run.update!(state: "failed", agent_provider: "claude")
    diagnostic("Steps::Base::StepFailed", "Claude is overloaded, please retry later.")

    expect(classification.classification).to eq("provider_transient")
    expect(classification.retryable).to eq(true)
  end

  # Regression: a Codex implement step that finished its work exited 1 with
  # no outcome, was classified an unretryable application error, and blocked
  # every Job stacked on it for days.
  it "retries an agent process that exited non-zero without an outcome" do
    run.update!(state: "failed", agent_provider: "codex", agent_outcome: nil)
    RunDiagnostic.create!(run: run, error_class: "Steps::Base::StepFailed", error_message: "agent exited 1", problem_code: "provider_transient")

    expect(classification.classification).to eq("provider_transient")
    expect(classification.retryable).to eq(true)
  end

  it "does not read an undeclared 'agent exited N' message as a provider transient" do
    run.update!(state: "failed", agent_provider: "codex", agent_outcome: nil)
    RunDiagnostic.create!(run: run, error_class: "Steps::Base::StepFailed", error_message: "agent exited 1")

    expect(classification.classification).to eq("application_error")
  end

  it "classifies Claude server_error outcomes as retryable provider transients" do
    run.update!(state: "failed", agent_provider: "claude", agent_outcome: "server_error")

    expect(classification.classification).to eq("provider_transient")
    expect(classification.retryable).to eq(true)
  end

  it "classifies Codex turn_failed outcomes as retryable even when earlier logs mention git failures" do
    run.update!(state: "failed", agent_provider: "codex", agent_outcome: "turn_failed")
    diagnostic("Steps::Base::StepFailed", "agent reported turn_failed")
    JobLog.append!(
      run: run,
      chunk: "[codex command] /bin/bash -lc 'git status && rg example' failed",
      kind: "tool_call"
    )

    expect(classification.classification).to eq("provider_transient")
    expect(classification.retryable).to eq(true)
  end

  it "classifies Octokit service-unavailable diagnostics as retryable provider transients" do
    run.update!(state: "failed", agent_provider: "codex")
    diagnostic(
      "Octokit::ServiceUnavailable",
      "POST https://api.github.com/repos/example/repo/merges: 503 - No server is currently available to handle this request."
    )

    result = classification

    expect(result.classification).to eq("provider_transient")
    expect(result.retryable).to eq(true)
  end

  it "classifies pr_open GitHub bad-gateway diagnostics as retryable provider transients" do
    run.step.update!(kind: "pr_open")
    run.update!(state: "failed", agent_provider: "codex")
    diagnostic(
      "Octokit::BadGateway",
      "POST https://api.github.com/repos/tkadauke/syrus/pulls: Server Error"
    )

    result = classification

    expect(result.classification).to eq("provider_transient")
    expect(result.retryable).to eq(true)
  end

  it "classifies bare colon-prefixed GitHub API 5xx response text as retryable provider transients" do
    run.update!(state: "failed", agent_provider: "codex")
    diagnostic(
      "Octokit::Error",
      "POST https://api.github.com/repos/example/repo/merges: 503 - No server is currently available to handle this request."
    )

    result = classification

    expect(result.classification).to eq("provider_transient")
    expect(result.retryable).to eq(true)
  end

  it "does not classify Ruby backtrace line numbers in the 500s as provider transients" do
    run.update!(state: "failed", agent_provider: "codex")
    record = diagnostic("NoMethodError", "undefined method `call' for nil")
    record.update!(
      error_backtrace: [
        "app/services/example_service.rb:503:in `call'",
        "app/jobs/example_job.rb:17:in `perform'"
      ].join("\n")
    )

    result = classification

    expect(result.classification).to eq("application_error")
    expect(result.retryable).to eq(false)
  end

  it "classifies Codex auth/config failures from the structured ConfigurationError class" do
    run.update!(state: "failed", agent_provider: "codex", agent_outcome: "turn_failed")
    diagnostic("AgentProviders::ConfigurationError", "CODEX_API_KEY is invalid or not configured.")

    expect(classification.classification).to eq("provider_auth_or_config")
  end

  it "does not infer provider_auth_or_config from an undeclared StandardError message" do
    run.update!(state: "failed", agent_provider: "codex", agent_outcome: "turn_failed")
    diagnostic("StandardError", "CODEX_API_KEY is invalid or not configured.")

    expect(classification.classification).not_to eq("provider_auth_or_config")
  end

  it "classifies expired provider auth before downstream MCP sidecar cleanup failures" do
    run.update!(state: "failed", agent_provider: "codex", agent_outcome: "mcp_sidecar_failed")
    diagnostic(
      "Codex::ProviderError",
      "HTTP 401 token_expired: Your access token could not be refreshed because you have since logged out or signed in to another account. Please sign in again."
    )
    JobLog.append!(
      run: run,
      chunk: "[mcp_sidecar] transport failed server=syrus-mcp-sidecar pid=95 error=SignalException: SIGTERM",
      kind: "system"
    )

    result = classification

    expect(result.classification).to eq("provider_auth_expired")
    expect(result.retryable).to eq(false)
  end

  it "classifies Codex failed token refresh stderr as expired provider auth" do
    run.update!(state: "failed", agent_provider: "codex", agent_outcome: "turn_failed")
    JobLog.append!(
      run: run,
      chunk: "[codex error] Failed to refresh token: auth error code: token_expired",
      kind: "system"
    )

    result = classification

    expect(result.classification).to eq("provider_auth_expired")
    expect(result.retryable).to eq(false)
  end

  # Permanent, not transient: retrying cannot help, so this must not be
  # marked retryable or the loop burns its whole budget on a refusal.
  it "classifies a refused model as a non-retryable provider fault" do
    run.update!(state: "failed", agent_provider: "codex", agent_outcome: "turn_failed")
    JobLog.append!(
      run: run,
      chunk: %([codex error] {"status":400,"error":{"message":"The 'gpt-5.5' model is not supported ) +
             %(when using Codex with a ChatGPT account."}}),
      kind: "system"
    )

    result = classification

    expect(result.classification).to eq(ProviderModelUnsupported::CLASSIFICATION)
    expect(result.retryable).to eq(false)
  end

  it "classifies the provider_model_unsupported outcome even without matching text" do
    run.update!(state: "failed", agent_provider: "codex", agent_outcome: ProviderModelUnsupported::OUTCOME)

    result = classification

    expect(result.classification).to eq(ProviderModelUnsupported::CLASSIFICATION)
    expect(result.retryable).to eq(false)
  end

  it "classifies a content refusal as retryable on another provider, not as transient" do
    run.update!(state: "failed", agent_provider: "codex", agent_outcome: "turn_failed")
    JobLog.append!(run: run, chunk: "[codex error] This content was flagged for possible cybersecurity risk. If this seems wrong, try rephrasing your request.", kind: "system")

    result = classification

    expect(result.classification).to eq(ProviderContentRefusal::CLASSIFICATION)
    expect(result.retryable).to eq(true)
  end

  it "classifies Codex websocket 401s as expired provider auth" do
    run.update!(state: "failed", agent_provider: "codex", agent_outcome: "turn_failed")
    diagnostic("CodexInvocation::Error", "websocket connection rejected with 401 Unauthorized")

    result = classification

    expect(result.classification).to eq("provider_auth_expired")
    expect(result.retryable).to eq(false)
  end

  it "classifies missing provider resume state as retryable" do
    run.update!(state: "failed", agent_provider: "codex", agent_outcome: "turn_failed")
    JobLog.append!(
      run: run,
      chunk: "[codex resume] resume for session 019f-missing did not complete successfully: thread/resume failed: no rollout found for thread id 019f-missing",
      kind: "system"
    )

    result = classification
    expect(result.classification).to eq("agent_resume_unavailable")
    expect(result.retryable).to eq(true)
  end

  it "classifies non-canonical Codex rollout filenames as resume-unavailable" do
    run.update!(state: "failed", agent_provider: "codex", agent_outcome: "turn_failed")
    JobLog.append!(
      run: run,
      chunk: "[codex resume] resume for session 019f-bad did not complete successfully: `rollout-restored-019f-bad.jsonl` does not have a canonical rollout filename",
      kind: "system"
    )

    result = classification
    expect(result.classification).to eq("agent_resume_unavailable")
    expect(result.retryable).to eq(true)
  end

  it "classifies agent wait misconceptions as retryable" do
    run.update!(state: "failed")
    diagnostic(
      "Steps::Base::AgentGaveUpWaiting",
      "agent ended with no repository diff after expecting a background command or ScheduleWakeup to continue this Step Run"
    )

    result = classification

    expect(result.classification).to eq("agent_gave_up_waiting")
    expect(result.retryable).to eq(true)
  end

  it "classifies an Errno::E2BIG argv-too-long agent failure as agent_invocation_too_large" do
    run.update!(state: "failed", agent_provider: "claude")
    diagnostic("Errno::E2BIG", "Argument list too long - claude")

    result = classification
    expect(result.classification).to eq("agent_invocation_too_large")
    expect(result.retryable).to eq(false)
  end

  it "classifies the adapter's structured prompt-too-long outcome without any log text" do
    run.update!(state: "failed", agent_provider: "claude", agent_outcome: "provider_prompt_too_long")

    expect(classification.classification).to eq("provider_prompt_too_long")
    expect(classification.retryable).to eq(false)
  end

  it "classifies provider prompt-size rejections before missing-tool or sidecar failures" do
    run.step.update!(kind: "adversarial_review")
    run.update!(state: "failed", agent_provider: "claude", agent_outcome: "invalid_request")
    diagnostic("Steps::Base::StepFailed", "agent didn't call submit_adversarial_review")
    JobLog.append!(run: run, chunk: "Claude API error: Prompt is too long", kind: "system")

    result = classification
    expect(result.classification).to eq("provider_prompt_too_long")
    expect(result.retryable).to eq(false)
  end

  it "classifies Codex context-window exhaustion before MCP sidecar failures" do
    run.step.update!(kind: "adversarial_review")
    run.update!(state: "failed", agent_provider: "codex", agent_outcome: "mcp_sidecar_failed")
    diagnostic("Steps::Base::StepFailed", "agent didn't call submit_adversarial_review")
    JobLog.append!(
      run: run,
      chunk: "[codex error] Codex ran out of room in the model's context window. Start a new thread or clear earlier history before retrying.",
      kind: "system"
    )

    result = classification
    expect(result.classification).to eq("provider_prompt_too_long")
    expect(result.retryable).to eq(false)
  end

  it "classifies a declared stdin race as a retryable infrastructure failure" do
    run.update!(state: "failed", agent_provider: "claude", agent_outcome: "turn_failed")
    diagnostic("Steps::Base::StepFailed", "agent reported turn_failed", problem_code: "stdin_race_failed")

    result = classification

    expect(result.classification).to eq("stdin_race_failed")
    expect(result.retryable).to eq(true)
  end

  it "does not read stdin-race wording from system logs" do
    run.update!(state: "failed", agent_provider: "claude", agent_outcome: "turn_failed")
    JobLog.append!(
      run: run,
      chunk: "Warning: no stdin data received in 3s, proceeding without it.\nError: No deferred tool marker found in the resumed session",
      kind: "system"
    )

    expect(classification.classification).not_to eq("stdin_race_failed")
  end

  it "does not mislabel an E2BIG failure whose command echoes --mcp-config as auth/config (regression)" do
    run.update!(state: "failed", agent_provider: "claude")
    diagnostic(
      "Errno::E2BIG",
      "Argument list too long - claude --print --mcp-config /tmp/syrus-mcp-50825.json --output-format stream-json"
    )

    expect(classification.classification).to eq("agent_invocation_too_large")
  end

  it "no longer treats a bare --mcp-config mention as a provider auth/config failure" do
    run.update!(state: "failed", agent_provider: "claude")
    diagnostic("RuntimeError", "spawn failed for claude --print --mcp-config /tmp/x.json --verbose")

    expect(classification.classification).not_to eq("provider_auth_or_config")
  end

  it "does not mislabel a rejected repair-commit push as auth/config just because the logged URL embeds x-access-token" do
    run.update!(state: "failed")
    diagnostic(
      "Steps::Base::StepFailed",
      "external_pr_merge: failed to push repair commits to contributor-branch: " \
      "git push https://x-access-token:[REDACTED]@github.com/acme/widgets.git exited 1\n" \
      "! [rejected] HEAD -> contributor-branch (fetch first)\n" \
      "Updates were rejected because the remote contains work that you do not have locally."
    )

    expect(classification.classification).not_to eq("provider_auth_or_config")
  end

  # Regression: a bare `auth` matched "webauthn" in an ordinary dependency
  # install log, so a main-branch grader whose `npm ci` hit a transient
  # extraction error was filed as a non-retryable provider auth/config failure.
  it "does not treat a dependency named webauthn in an install log as provider auth/config" do
    run.update!(state: "failed")
    diagnostic("Steps::Base::StepFailed", "immutable source prepare command failed: npm ci")
    JobLog.append!(run: run, chunk: "Installing webauthn 3.5.1", kind: "system")
    JobLog.append!(
      run: run,
      chunk: "npm warn deprecated @github/webauthn-json@2.1.1: Deprecated: Modern browsers support built-in WebAuthn JSON methods.",
      kind: "system"
    )
    JobLog.append!(run: run, chunk: "npm warn tar TAR_ENTRY_ERROR ENOENT: no such file or directory, lstat 'node_modules/@x'", kind: "system")

    expect(classification.classification).not_to eq("provider_auth_or_config")
  end

  # Regression: grader logs carry test names. A database outage failed graders
  # whose output listed "automatically exchanges Codex OAuth callbacks", and
  # the bare word OAuth filed them as non-retryable provider auth failures.
  it "does not treat a test name mentioning OAuth in grader output as provider auth/config" do
    run.update!(state: "failed")
    diagnostic("ActiveRecord::ConnectionNotEstablished", "Can't connect to server on 'syrus-mysql' (115)")
    JobLog.append!(run: run, chunk: "App > automatically exchanges Codex OAuth callbacks received over ActionCable", kind: "system")

    expect(classification.classification).not_to eq("provider_auth_or_config")
  end

  # Deliberately dropped legacy behaviour: undeclared StandardError rows whose
  # message merely says "OAuth token expired" or "403 Forbidden" used to be
  # classified from that text. The message can carry agent or tool prose, so
  # only declared problems and structured exception classes decide now.
  [
    "OAuth token expired",
    "auth error: provider rejected the request",
    "Request failed: the access token is invalid, please reauthorize.",
    "invalid provider credential",
    "403 Forbidden",
    "Permission denied @ rb_sysopen"
  ].each do |message|
    it "does not infer provider auth/config from the free text #{message.inspect}" do
      run.update!(state: "failed")
      diagnostic("StandardError", message)

      expect(classification.classification).not_to eq("provider_auth_or_config")
    end
  end

  it "classifies AgentProviders::ConfigurationError as provider auth/config" do
    run.update!(state: "failed")
    diagnostic("AgentProviders::ConfigurationError", "api key missing")

    expect(classification.classification).to eq("provider_auth_or_config")
  end

  it "classifies a rejected repair-commit push as branch_diverged when the step declared that problem, despite the logged x-access-token URL" do
    run.update!(state: "failed")
    diagnostic(
      "Steps::ExternalPrMerge::RemoteBranchAdvancedRebaseConflict",
      "external_pr_merge: remote branch contributor-branch advanced and could not be reconciled: " \
      "git push https://x-access-token:[REDACTED]@github.com/acme/widgets.git exited 1\n" \
      "! [rejected] HEAD -> contributor-branch (fetch first)\n" \
      "Updates were rejected because the remote contains work that you do not have locally."
    ).update!(problem_code: "branch_diverged")

    result = classification

    expect(result.classification).to eq("branch_diverged")
    expect(result.retryable).to eq(false)
  end

  it "classifies rate limits from the typed agent outcome" do
    run.update!(state: "failed", agent_outcome: "rate_limit")

    expect(classification.classification).to eq("rate_limited")
  end

  it "does not treat GitHub API rate_limited log rows as provider rate-limit evidence" do
    run.update!(state: "failed")
    JobLog.append!(run: run, chunk: "GitHub API rate limit", kind: "rate_limited")

    expect(classification.classification).not_to eq("rate_limited")
  end

  # A grader killed on time and a grader that failed its assertions are
  # different problems with different owners. Both used to read
  # "failed (exit <code>)" -- with the timeout's code being 124 or blank -- so
  # roughly a quarter of "grader failures" over a production day were actually
  # timeouts, and "the default branch is red" could not be trusted.
  it "classifies an explicit grader timeout as a timeout, not a grader failure" do
    run.update!(state: "failed")
    run.step.update!(kind: "grader")
    diagnostic("Steps::Base::StepFailed", "grader rspec-ci timed out (exit none)")

    expect(classification.classification).to eq("timeout")
  end

  it "still classifies a genuine grader failure as a grader failure" do
    run.update!(state: "failed")
    run.step.update!(kind: "grader")
    diagnostic("Steps::Base::StepFailed", "grader rspec-ci failed (exit 1)", problem_code: "grader_failure")

    expect(classification.classification).not_to eq("timeout")
  end

  it "does not classify internal snake_case rate-limit action text as provider rate-limit evidence" do
    run.update!(state: "failed", agent_provider: "codex")
    diagnostic("Steps::Base::StepFailed", "grader rspec failed (exit 1)", problem_code: "grader_failure")
    JobLog.append!(
      run: run,
      chunk: "ActiveRecord::PendingMigrationError: Migrations are pending. To resolve this issue, run bin/rails db:migrate RAILS_ENV=test.",
      kind: "grade_log"
    )
    JobLog.append!(
      run: run,
      chunk: "work_engine repair_plan action=schedule_retry_after_rate_limit target=#{run.id}",
      kind: "system"
    )

    result = classification

    # Pending-migration prose in grader output no longer decides the outcome.
    expect(result.classification).not_to eq("validation_or_user_error")
    expect(result.retryable).to eq(false)
  end

  it "does not classify agent-reported snake_case rate_limit text as provider rate-limit evidence" do
    run.update!(state: "failed", agent_provider: "claude")
    JobLog.append!(run: run, chunk: "FAIL: Steps::Base::StepFailed: agent reported rate_limit", kind: nil)

    expect(classification.classification).not_to eq("rate_limited")
  end

  # An opaque GitError is no longer assumed to be a corrupt workspace; only a
  # declared git_state_corrupt Problem or AgentBrokeGitState says so.
  it "does not classify Git's ambiguous HEAD help text as provider rate-limit evidence" do
    run.update!(state: "failed", agent_provider: "claude")
    diagnostic(
      "GitRunner::GitError",
      "git rev-parse HEAD exited 128\n" \
        "fatal: ambiguous argument 'HEAD': unknown revision or path not in the working tree.\n" \
        "Use '--' to separate paths from revisions, like this:\n" \
        "'git <command> [<revision>...] -- [<file>...]'\n" \
        "HEAD"
    )

    result = classification

    expect(result.classification).to eq("git_failure")
    expect(result.retryable).to eq(false)
  end

  it "does not classify agent summaries as provider rate-limit evidence" do
    run.update!(state: "failed", agent_provider: "claude", agent_summary: "Claude API error: HTTP 429 too many requests")

    expect(classification.classification).not_to eq("rate_limited")
  end

  # Regression (formal/SyrusModel/AssociationOrder.lean): `job_logs` has a
  # default ascending order, and `.order(sequence: :desc)` only appended to
  # it, so "the recent logs" were the run's first 25 lines. A rate limit at
  # the end of a long run was never seen.
  it "reads the run's most recent log lines, not its first ones" do
    run.update!(state: "failed", agent_provider: "claude")
    run.step.update!(kind: "implement")
    29.times { |index| JobLog.append!(run: run, chunk: "step #{index} ok", kind: "system") }
    JobLog.append!(run: run, chunk: "Claude API error: Your monthly usage limit for model claude-sonnet-4 has been exhausted.", kind: "system")

    expect(classification.classification).to eq("provider_usage_limit")
  end

  it "does not classify provider terminal log rate-limit text without a typed outcome" do
    run.update!(state: "failed", agent_provider: "claude")
    JobLog.append!(run: run, chunk: "Claude API error: HTTP 429 too many requests", kind: "system")

    expect(classification.classification).not_to eq("rate_limited")
  end

  # Regression: a main grader's `npm ci` hit ECONNRESET. `auth` matched the
  # `@github/webauthn-json` deprecation warning in the same output, so the
  # network blip was recorded as non-retryable provider auth/config.
  def failed_prepare_grader_run(log)
    workflow = Workflow.create!(job: job, trigger_kind: "main_grader", agent_provider: "codex")
    grader_step = Step.create!(workflow: workflow, kind: "grader", position: 0)
    grader_run = Run.create!(job: job, user: job.user, step: grader_step, trigger_kind: "main_grader",
                             state: "failed", agent_provider: "codex", finished_at: Time.current)
    RunDiagnostic.create!(run: grader_run, error_class: "Steps::Base::StepFailed",
                          error_message: "immutable source prepare command failed: npm ci")
    JobLog.append!(run: grader_run, chunk: log, kind: "system")
    grader_run
  end

  it "classifies a dependency install that lost its registry connection as retryable network noise" do
    grader_run = failed_prepare_grader_run(<<~LOG)
      npm warn deprecated @github/webauthn-json@2.1.1: Deprecated: Modern browsers support built-in WebAuthn JSON methods.
      npm error code ECONNRESET
      npm error network aborted
      FAIL: Steps::Base::StepFailed: immutable source prepare command failed: npm ci
    LOG

    result = described_class.persist!(grader_run)

    expect(result.classification).to eq("prepare_network_transient")
    expect(result.retryable).to eq(true)
    expect(Steps::GraderCollect::INFRASTRUCTURE_FAILURE_CLASSIFICATIONS).to include("prepare_network_transient")
  end

  it "does not read a webauthn package name as provider auth" do
    grader_run = failed_prepare_grader_run(<<~LOG)
      npm warn deprecated @github/webauthn-json@2.1.1: Deprecated
      npm error code ERESOLVE
      npm error could not resolve dependency tree
      FAIL: Steps::Base::StepFailed: immutable source prepare command failed: npm ci
    LOG

    expect(described_class.persist!(grader_run).classification).not_to eq("provider_auth_or_config")
  end

  it "does not classify grader output mentioning rate-limit migration names as a rate limit" do
    workflow = Workflow.create!(job: job, trigger_kind: "merge_train", agent_provider: "codex")
    grader_step = Step.create!(workflow: workflow, kind: "grader", position: 0)
    grader_run = Run.create!(
      job: job,
      user: job.user,
      step: grader_step,
      trigger_kind: "merge_train",
      state: "failed",
      agent_provider: "codex",
      finished_at: Time.current
    )
    RunDiagnostic.create!(
      run: grader_run,
      error_class: "Steps::Base::StepFailed",
      error_message: "grader rspec failed (exit 1)",
      problem_code: "grader_failure"
    )
    JobLog.append!(
      run: grader_run,
      chunk: "You have 282 pending migrations:\n  20260503100000 AddGhRateLimitToUsers\nRun `bin/rails db:migrate` to update your database then try again.",
      kind: "grade_log"
    )

    result = described_class.persist!(grader_run)

    expect(result.classification).not_to eq("rate_limited")
    expect(result.classification).to eq("grader_failure")
  end

  it "classifies provider usage-limit exhaustion separately from retryable rate limits" do
    run.update!(
      state: "failed",
      agent_provider: "claude",
      agent_outcome: "provider_usage_limit"
    )
    JobLog.append!(
      run: run,
      chunk: "Claude API error: HTTP 429: monthly usage limit for model claude-sonnet-4 exhausted",
      kind: "system"
    )

    result = classification
    expect(result.classification).to eq("provider_usage_limit")
    expect(result.retryable).to eq(false)
  end

  it "classifies Claude extra-usage exhaustion as a provider usage limit" do
    run.update!(state: "failed", agent_provider: "claude")
    run.step.update!(kind: "implement")
    JobLog.append!(
      run: run,
      chunk: "Claude API error: You're out of extra usage · resets 7am (America/New_York)",
      kind: "system"
    )

    result = classification
    expect(result.classification).to eq("provider_usage_limit")
    expect(result.retryable).to eq(false)
  end

  it "classifies Claude monthly model quota exhaustion as a provider usage limit" do
    run.update!(state: "failed", agent_provider: "claude")
    run.step.update!(kind: "implement")
    JobLog.append!(
      run: run,
      chunk: "Claude API error: Your monthly usage limit for model claude-sonnet-4 has been exhausted.",
      kind: "system"
    )

    expect(classification.classification).to eq("provider_usage_limit")
  end

  it "classifies Codex weekly model quota exhaustion as a provider usage limit" do
    run.update!(state: "failed", agent_provider: "codex")
    run.step.update!(kind: "implement")
    JobLog.append!(
      run: run,
      chunk: "[codex error] model gpt-5.5: Your weekly usage limit has been exhausted for this model. Check billing to continue.",
      kind: "system"
    )

    expect(classification.classification).to eq("provider_usage_limit")
  end

  it "does not classify generic billing or quota words in ordinary agent logs as provider usage exhaustion" do
    run.update!(state: "failed", agent_provider: "codex")
    run.step.update!(kind: "implement")
    JobLog.append!(
      run: run,
      chunk: "Feature spec failed: customer quota is exhausted on the billing plan screen.",
      kind: "agent_log"
    )

    expect(classification.classification).not_to eq("provider_usage_limit")
  end

  it "does not classify unrelated PR copy mentioning billing as provider usage exhaustion" do
    run.update!(
      state: "failed",
      agent_provider: "codex",
      agent_outcome: "turn_failed",
      agent_pr_body: "This PR updates the billing page copy when a customer quota is exhausted."
    )
    diagnostic("CodexInvocation::Error", "agent turn failed")

    expect(classification.classification).not_to eq("provider_usage_limit")
  end

  it "does not classify unrelated PR copy mentioning 429s as rate-limited" do
    run.update!(
      state: "failed",
      agent_provider: "codex",
      agent_outcome: "turn_failed",
      agent_pr_body: "Document how the app renders HTTP 429 too many requests."
    )
    diagnostic("CodexInvocation::Error", "agent turn failed")

    expect(classification.classification).not_to eq("rate_limited")
  end

  it "does not classify Codex model metadata decode failures as usage exhaustion" do
    run.update!(state: "failed", agent_provider: "codex")
    run.step.update!(kind: "implement")
    diagnostic(
      "CodexInvocation::Error",
      "failed to refresh available models: failed to decode models response: unknown variant `max`, expected one of none/minimal/low/medium/high/xhigh"
    )

    result = classification

    expect(result.classification).to eq("provider_transient")
    expect(result.classification).not_to eq("provider_usage_limit")
  end

  it "does not classify non-agentic grader output mentioning usage-limit UI as provider exhaustion" do
    workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", agent_provider: "codex")
    grader_step = Step.create!(workflow: workflow, kind: "grader", position: 0)
    grader_run = Run.create!(
      job: job,
      user: job.user,
      step: grader_step,
      trigger_kind: "auto_merge",
      state: "failed",
      agent_provider: "codex",
      finished_at: Time.current
    )
    RunDiagnostic.create!(run: grader_run, error_class: "Steps::Base::StepFailed", error_message: "grader react-tests failed (exit 2)", problem_code: "grader_failure")
    JobLog.append!(run: grader_run, chunk: "shows a red usage-limit warning in the job detail header", kind: "grade_log")

    result = described_class.persist!(grader_run)

    expect(result.classification).not_to eq("provider_usage_limit")
  end

  # Regression: the bare word "timeout" is not a timeout. A deterministic
  # `bundle install` failure read as a retryable timeout because the log
  # installed the `timeout` gem, and grader_collect reports
  # "configured_timeout=" for graders that finished in seconds.
  describe "timeout evidence" do
    def failed_with_log(step_kind, message, chunk)
      run.step.update_columns(kind: step_kind)
      run.update!(state: "failed")
      JobLog.append!(run: run, chunk: chunk, kind: "system")
      diagnostic("Steps::Base::StepFailed", message)
    end

    it "does not read a gem named timeout in install output as a timeout" do
      failed_with_log("prepare", "prepare command failed (exit 5) in /tmp/w: bundle install",
                      "Fetching timeout 0.6.1\nInstalling timeout 0.6.1\nInstalling mysql2 0.5.7 with native extensions")

      expect(classification.classification).not_to eq("timeout")
    end

    it "does not read a grader's configured timeout as a timeout" do
      failed_with_log("grader_collect", "required graders failed",
                      "[grader_collect] inconclusive grader feature-slugs: configured_timeout=60s observed_duration=3.9s " \
                      "process_outcome=succeeded assertion_failures_present=false")

      expect(classification.classification).not_to eq("timeout")
    end

    {
      "a timed_out process outcome" => "[grader_collect] inconclusive grader rspec: configured_timeout=600s observed_duration=601.4s process_outcome=timed_out",
      "timed out after N" => "[prepare] failure: prepare command failed (timed out after 600s)",
      "a Net::ReadTimeout" => "MCP proxy error: Net::ReadTimeout: Net::ReadTimeout with #<TCPSocket:(closed)>",
      "execution expired" => "Faraday::ConnectionFailed: execution expired",
      "exit status 124" => "command exited 124"
    }.each do |signal, chunk|
      # An agent's own test output prints all of these; only the run's
      # structured outcome, error class or spawned process decides.
      it "does not read #{signal} in a non-grader step's text as a timeout" do
        failed_with_log("implement", "step failed", chunk)

        expect(classification.classification).not_to eq("timeout")
      end
    end

    it "still classifies a timeout error class as a timeout" do
      run.update!(state: "failed")
      diagnostic("Net::ReadTimeout", "Net::ReadTimeout with #<TCPSocket:(closed)>")

      expect(classification).to have_attributes(classification: "timeout", retryable: true)
    end

    it "still classifies a timed_out agent outcome as a timeout" do
      run.update!(state: "failed", agent_outcome: "timed_out")

      expect(classification.classification).to eq("timeout")
    end
  end

  describe "process death evidence" do
    it "does not read 'killed' or 'terminated' prose as a dead worker" do
      run.update!(state: "failed")
      diagnostic("Steps::Base::StepFailed", "agent reported error")
      JobLog.append!(run: run, kind: "system", chunk: "killed the dev server; process terminated by SIGKILL")

      expect(classification.classification).to eq("application_error")
    end

    it "does not let death prose mask a structured outcome ordered after it" do
      run.update!(state: "failed", agent_outcome: "error_max_turns")
      JobLog.append!(run: run, kind: "system", chunk: "killed the dev server")

      expect(classification.classification).to eq("agent_max_turns")
    end

    it "still classifies a recorded ProcessPrunedError as a dead worker" do
      run.update!(state: "failed")
      diagnostic("ProcessPrunedError", "process pruned")

      expect(classification).to have_attributes(classification: "worker_died", retryable: true)
    end
  end

  it "does not read non-fast-forward or branch-diverged prose as a diverged branch" do
    run.update!(state: "failed")
    diagnostic("Steps::Base::StepFailed", "agent saw a non-fast-forward and a branch diverged message")

    expect(classification.classification).to eq("application_error")
  end

  it "classifies process timeouts from SpawnedProcess outcome" do
    run.update!(state: "failed")
    process("silent_timed_out")

    expect(classification.classification).to eq("timeout")
  end

  it "classifies git clone timeouts as retryable workspace clone failures" do
    run.update!(state: "failed")
    process("timed_out", kind: "git", command: "git clone --branch main https://github.com/acme/widgets.git /tmp/workflows/123")

    result = classification

    expect(result.classification).to eq("workspace_clone_timeout")
    expect(result.retryable).to eq(true)
    expect(result.reason).to include("clone timed out")
  end

  it "classifies failed grader steps before worker-death noise" do
    run.step.update!(kind: "preflight_grader")
    run.update!(state: "failed")
    diagnostic("Steps::Base::StepFailed", "grader react-tests failed (exit 1)", problem_code: "grader_failure")
    JobLog.append!(
      run: run,
      chunk: "Run was cancelled after the workflow terminated downstream retries.",
      kind: "system"
    )
    process("stopped")

    result = classification

    expect(result.classification).to eq("grader_failure")
    expect(result.retryable).to eq(false)
  end

  it "classifies cgroup oom_kill evidence before grader failure diagnostics" do
    run.step.update!(kind: "grader")
    run.update!(state: "failed")
    diagnostic("Steps::Base::StepFailed", "grader rspec failed (exit 1)")
    SpawnedProcess.create!(
      run: run,
      workflow: run.workflow,
      kind: "grader",
      command: "bin/rspec",
      hostname: "worker-1",
      started_at: 5.minutes.ago,
      finished_at: 4.minutes.ago,
      outcome: "failed",
      resource_attribution: {
        "cgroup" => {
          "state" => "applied",
          "memory_events" => { "oom_kill" => 1 }
        }
      }
    )

    result = classification

    expect(result.classification).to eq("process_memory_limit_exceeded")
    expect(result.retryable).to eq(true)
  end

  it "refreshes an existing worker-death classification when a late grader diagnostic arrives" do
    run.step.update!(kind: "grader")
    run.update!(state: "failed", agent_outcome: "worker_died", finished_at: Time.current)
    create_resource_summary!(run: run, host_pressure_level: "critical", host_pressure_reasons: [ "IO pressure 55.0% >= 50%" ])
    described_class.persist!(run)

    expect(run.reload.run_failure_classification.classification).to eq("worker_died_under_resource_pressure")

    diagnostic("Steps::Base::StepFailed", "grader react-tests-focused failed (exit 1)", problem_code: "grader_failure")

    expect(run.reload.run_failure_classification).to have_attributes(
      classification: "grader_failure",
      retryable: false
    )
  end

  it "does not classify a failed grader as timeout just because output mentions timeout" do
    run.step.update!(
      kind: "grader",
      details: {
        "name" => "work-engine-simulations",
        "exit_code" => 1,
        "timed_out" => false,
        "output" => "auto retry timeout budget scenario failed for a semantic reason"
      }
    )
    run.update!(state: "failed")
    diagnostic("Steps::Base::StepFailed", "grader work-engine-simulations failed (exit 1)", problem_code: "grader_failure")
    JobLog.append!(run: run, chunk: "timeout appears in a scenario name, not as the process outcome", kind: "grade_log")
    process("failed")

    result = classification

    expect(result.classification).to eq("grader_failure")
    expect(result.retryable).to eq(false)
  end

  it "still classifies grader process timeouts as timeout" do
    run.step.update!(
      kind: "grader",
      details: {
        "name" => "work-engine-simulations",
        "exit_code" => 124,
        "timed_out" => true,
        "output" => "[timed out after 15 minutes]"
      }
    )
    run.update!(state: "failed")
    diagnostic("Steps::Base::StepFailed", "grader work-engine-simulations failed (exit 124)")

    result = classification

    expect(result.classification).to eq("timeout")
    expect(result.retryable).to eq(true)
  end

  it "does not classify an orphaned subprocess as worker death when a concrete app error is present" do
    run.update!(state: "failed")
    diagnostic(
      "Steps::Base::StepFailed",
      "summarize refused to rewrite commit message because workspace HEAD abc does not contain implement run HEAD def"
    )
    process("orphaned")

    result = classification

    expect(result.classification).to eq("application_error")
    expect(result.retryable).to eq(false)
  end

  it "classifies GitHub 502s as provider transients even when subprocess cleanup marked a child orphaned" do
    run.update!(state: "failed", agent_provider: "codex")
    diagnostic(
      "Octokit::BadGateway",
      "POST https://api.github.com/repos/tkadauke/syrus/pulls: 502 - Server Error"
    )
    process("orphaned")

    result = classification

    expect(result.classification).to eq("provider_transient")
    expect(result.retryable).to eq(true)
  end

  it "classifies GitHub already-existing PR validation as validation, not worker death" do
    run.update!(state: "failed", agent_provider: "codex")
    diagnostic(
      "Octokit::UnprocessableEntity",
      "POST https://api.github.com/repos/tkadauke/syrus/pulls: 422 - Validation Failed: A pull request already exists for tkadauke:syrus/direct-753."
    )
    process("orphaned")

    result = classification

    expect(result.classification).to eq("validation_or_user_error")
    expect(result.retryable).to eq(false)
  end

  it "does not read an agent's CannotProceed reason as provider auth evidence" do
    run.update!(state: "failed")
    diagnostic("Steps::Base::CannotProceed", "curl returned 403 Forbidden and permission denied from the app under test")

    expect(classification.classification).not_to eq("provider_auth_or_config")
  end

  it "classifies a declared checkout-contention Problem as retryable, and ignores the same words in grade logs" do
    run.step.update!(kind: "grader")
    run.update!(state: "failed")
    run_diagnostic = diagnostic("Steps::Base::StepFailed", "grader rspec failed (exit 1)", problem_code: "grader_failure")
    JobLog.append!(
      run: run,
      chunk: "Another bin/rspec-fast run is already active in this checkout; refusing to share SQLite test databases.",
      kind: "system"
    )

    expect(classification.classification).not_to eq("database_lock")

    run_diagnostic.update!(problem_code: "database_lock")
    result = classification

    expect(result.classification).to eq("database_lock")
    expect(result.retryable).to eq(true)
  end

  it "classifies ActiveRecord connection exhaustion as retryable database contention" do
    run.update!(state: "failed")
    diagnostic(
      "ActiveRecord::ConnectionNotEstablished",
      "Mysql2::Error: Too many connections"
    )

    result = classification

    expect(result.classification).to eq("database_lock")
    expect(result.retryable).to eq(true)
    expect(result.reason).to include("connection exhaustion")
  end

  it "classifies a declared table-full error as retryable database capacity" do
    run.update!(state: "failed")
    diagnostic("ActiveRecord::StatementInvalid", "Mysql2::Error: The table 'job_logs' is full", problem_code: "database_capacity")

    result = classification

    expect(result.classification).to eq("database_capacity")
    expect(result.retryable).to eq(true)
  end

  # Regression: a rollout renamed coverage_snapshots while Runs on the
  # previous release were still executing; both failed as a non-retryable
  # application_error and their Jobs went to failed.
  it "classifies a declared missing table or column from old code after a migration as retryable schema skew" do
    run.update!(state: "failed")
    diagnostic("ActiveRecord::StatementInvalid", "Mysql2::Error: Table 'x.coverage_snapshots' doesn't exist", problem_code: "schema_version_skew")

    expect(classification).to have_attributes(classification: "schema_version_skew", retryable: true)
  end

  it "does not read database failure text from the message of an undeclared StatementInvalid" do
    [
      "SQLite3::SQLException: no such table: widgets",
      "Mysql2::Error: Unknown column 'jobs.retired_flag' in 'where clause'",
      "Mysql2::Error: record file full"
    ].each do |message|
      run.run_diagnostic&.destroy!
      run.reload.update!(state: "failed")
      diagnostic("ActiveRecord::StatementInvalid", message)
      run.run_failure_classification&.destroy!

      expect(described_class.classify(run.reload).classification).to eq("application_error"), message
    end
  end

  it "does not read an agent's SQLite 'database is locked' output as a database lock" do
    run.update!(state: "failed")
    diagnostic("Steps::Base::StepFailed", "agent reported error")
    JobLog.append!(run: run, kind: "system", chunk: "SQLite3::BusyException: database is locked")

    expect(classification.classification).to eq("application_error")
  end

  it "classifies a raw SQLite3::BusyException raised in Syrus's own process as a database lock" do
    run.update!(state: "failed")
    diagnostic("SQLite3::BusyException", "database is locked")

    expect(classification).to have_attributes(classification: "database_lock", retryable: true)
  end

  it "classifies a full worker disk as retryable disk_full infrastructure" do
    run.update!(state: "failed")
    diagnostic(
      "Errno::ENOSPC",
      "No space left on device @ rb_sysopen - /home/rails/.syrus/foo"
    )

    result = classification

    expect(result.classification).to eq("disk_full")
    expect(result.retryable).to eq(true)
    expect(result.reason).to include("disk was full")
  end

  it "classifies worker and agent process death" do
    run.update!(state: "failed", agent_outcome: "worker_died")
    process("orphaned")

    expect(classification.classification).to eq("worker_died")
  end

  it "classifies git-state failures" do
    run.update!(state: "failed", agent_outcome: "git_state_corrupt")
    diagnostic("Steps::Base::AgentBrokeGitState", "branch has no common ancestor with origin/main")

    expect(classification.classification).to eq("git_state_corrupt")
  end

  it "classifies a declared refused reclone of a merge-train workspace as rebuild-required" do
    run.workflow.update!(trigger_kind: "merge_train")
    run.update!(state: "failed")
    diagnostic("WorkflowWorkspace::RecloneRefused", "git rev-parse --verify HEAD exited 128", problem_code: "merge_train_rebuild_required")

    expect(classification).to have_attributes(classification: "merge_train_rebuild_required", retryable: false)
  end

  it "classifies a declared refused reclone as non-retryable git state corruption" do
    run.update!(state: "failed")
    diagnostic("WorkflowWorkspace::RecloneRefused", "git rev-parse --verify HEAD exited 128", problem_code: "git_state_corrupt")

    expect(classification).to have_attributes(classification: "git_state_corrupt", retryable: false)
  end

  # The reclone notice is routine and a failing run's prose can quote it; none
  # of that wording decides a workspace classification any more.
  it "does not read workspace no-HEAD wording from an undeclared failure" do
    run.workflow.update!(trigger_kind: "merge_train")
    run.update!(state: "failed")
    diagnostic(
      "Steps::Base::AgentReportedError",
      "existing workflow workspace at /tmp/workflows/123 has no valid HEAD; refusing to discard possible agent work"
    )

    expect(classification.classification).to eq("application_error")
  end

  it "classifies an empty-commit amend as empty_commit, not git_state_corrupt (regression)" do
    run.update!(state: "failed")
    # A GitRunner::GitError whose error_class alone would match git_state_corrupt?,
    # but the message is the benign empty-commit case — empty_commit? must win.
    diagnostic(
      "GitRunner::GitError",
      "git commit --amend failed\nYou asked to amend the most recent commit, but doing so would make it empty."
    )

    result = classification
    expect(result.classification).to eq("empty_commit")
    expect(result.retryable).to eq(false)
  end

  it "classifies a GitHub 5xx '[remote rejected]' push failure as retryable, not git_state_corrupt" do
    run.update!(state: "failed")
    # Same shape as the empty_commit regression above: a
    # GitRunner::GitError whose error_class alone would match
    # git_state_corrupt?, but the message is a transient server-side push
    # refusal (not a real non-fast-forward/lease conflict, and not corrupt
    # local git state) — git_transport_transient? must win.
    diagnostic(
      "GitRunner::GitError",
      "git push --force-with-lease=refs/heads/syrus/direct-5004:abc123 " \
      "https://x-access-token:redacted@github.com/owner/repo.git " \
      "syrus/direct-5004:refs/heads/syrus/direct-5004 exited 1\n" \
      "remote: Internal Server Error\n" \
      "To github.com:owner/repo.git\n" \
      " ! [remote rejected] syrus/direct-5004 -> syrus/direct-5004 (Internal Server Error)\n" \
      "error: failed to push some refs to 'github.com:owner/repo.git'"
    )

    result = classification

    expect(result.classification).to eq("git_transport_transient")
    expect(result.retryable).to eq(true)
  end

  # Regression: a grader_collect whose workflow directory vanished (the spawn's
  # chdir raised ENOENT on the root, graders ended missing_exit_status) was a
  # "timeout" only because its log prints configured_timeout=, and became an
  # unretried application_error once that stopped counting. Rows recorded
  # before the source declared workspace_lost still classify as it.
  it "classifies a recorded ENOENT on the workflow workspace root as a retryable workspace loss" do
    run.step.update_columns(kind: "grader_collect")
    run.update!(state: "failed")
    JobLog.append!(run: run, kind: "system",
                   chunk: "[grader_collect] inconclusive grader rspec-ci-serial: configured_timeout=9000s observed_duration=nils process_outcome=missing_exit_status")
    diagnostic("Errno::ENOENT", "No such file or directory - /syrus-home/.syrus/workflows/66664")

    expect(classification).to have_attributes(classification: "workspace_lost", retryable: true)
  end

  it "does not call an ENOENT inside the workspace a workspace loss" do
    run.update!(state: "failed")
    diagnostic("Errno::ENOENT", "No such file or directory @ rb_sysopen - /syrus-home/.syrus/workflows/66664/config/missing.yml")

    expect(classification.classification).not_to eq("workspace_lost")
  end

  # Regression: once the bare word "timeout" stopped counting, a recorded
  # GitHub connection failure lost the retry it only ever got from its
  # backtrace's `Timeout.timeout` frames.
  it "classifies a recorded connection failure to GitHub as a retryable GitHub API failure" do
    run.update!(state: "failed")
    run.create_run_diagnostic!(
      error_class: "Faraday::ConnectionFailed",
      error_message: "Failed to open TCP connection to api.github.com:443 (No route to host - connect(2) for \"api.github.com\" port 443)",
      error_backtrace: "/gems/timeout-0.6.1/lib/timeout.rb:304:in 'Timeout.timeout'"
    )

    expect(classification).to have_attributes(classification: "github_api_transient", retryable: true)
  end

  # Regression: an earlier, harmless fetch of a branch that did not exist yet
  # ("couldn't find remote ref", routine before a first push) sat in the
  # recent logs, and the permanent-failure veto read all of them, so the
  # GitHub 500 on the push itself became a non-retryable git_state_corrupt.
  # Only the failing command's own output decides.
  it "decides a Git failure's transience from the failing command's output, not unrelated earlier log lines" do
    run.update!(state: "failed")
    JobLog.create!(run: run, sequence: 900, kind: "system", chunk: "fatal: couldn't find remote ref refs/heads/syrus/direct-5004")
    diagnostic(
      "GitRunner::GitError",
      "git push --force-with-lease=refs/heads/syrus/direct-5004 https://x-access-token:redacted@github.com/owner/repo.git " \
      "HEAD:refs/heads/syrus/direct-5004 exited 1\n" \
      "remote: Internal Server Error\n" \
      " ! [remote rejected]     HEAD -> syrus/direct-5004 (Internal Server Error)\n" \
      "error: failed to push some refs to 'https://github.com/owner/repo.git'"
    )

    expect(classification).to have_attributes(classification: "git_transport_transient", retryable: true)
  end

  {
    "ls-remote connection failure" =>
      "git ls-remote --heads https://github.com/owner/repo.git refs/heads/topic exited 128\n" \
      "fatal: unable to access 'https://github.com/owner/repo.git/': Failed to connect to github.com port 443: Could not connect to server",
    "clone DNS failure" =>
      "git clone https://github.com/owner/repo.git /tmp/repo exited 128\n" \
      "fatal: unable to access 'https://github.com/owner/repo.git/': Could not resolve host: github.com",
    "fetch connection reset" =>
      "git fetch origin refs/heads/main exited 128\n" \
      "fatal: unable to access 'https://github.com/owner/repo.git/': Recv failure: Connection reset by peer",
    "fetch HTTP 503" =>
      "git fetch origin refs/heads/main exited 128\n" \
      "fatal: unable to access 'https://github.com/owner/repo.git/': The requested URL returned error: 503"
  }.each do |example, message|
    it "classifies #{example} as a retryable Git transport failure" do
      run.update!(state: "failed")
      diagnostic("GitRunner::GitError", message)

      result = classification

      expect(result).to have_attributes(classification: "git_transport_transient", retryable: true)
    end
  end

  {
    "authentication" => "git fetch exited 128\nfatal: Authentication failed for 'https://github.com/owner/repo.git/'",
    "missing ref" => "git fetch origin refs/heads/deleted exited 128\nfatal: couldn't find remote ref refs/heads/deleted",
    "repository missing" => "git clone exited 128\nremote: Repository not found.\nfatal: repository 'https://github.com/owner/missing.git/' not found"
  }.each do |example, message|
    it "keeps #{example} Git failures non-retryable" do
      run.update!(state: "failed")
      diagnostic("GitRunner::GitError", message)

      result = classification

      expect(result.classification).not_to eq("git_transport_transient")
      expect(result.retryable).to eq(false)
    end
  end

  it "does not classify a genuine non-fast-forward push rejection as git_transport_transient" do
    run.update!(state: "failed")
    diagnostic(
      "GitRunner::GitError",
      "git push exited 1\n" \
      " ! [rejected]        HEAD -> syrus/direct-5004 (non-fast-forward)\n" \
      "error: failed to push some refs to 'github.com:owner/repo.git'"
    )

    result = classification

    expect(result.classification).not_to eq("git_transport_transient")
  end

  it "classifies branch divergence as non-retryable" do
    run.update!(state: "failed")
    diagnostic("Steps::PrOpen::BranchDiverged", "PR branch changed before Syrus could push WF-123")

    expect(classification.classification).to eq("branch_diverged")
    expect(classification.retryable).to eq(false)
  end

  it "classifies stale merge-train reconciliation heads as rebuild-required" do
    run.update!(state: "failed")
    diagnostic(
      "Steps::Base::StepFailed",
      "merge_train_reconcile: built integration branch syrus/merge-train-epic-1-2 at abc123 is unavailable; rebuild required"
    ).update!(problem_code: "merge_train_rebuild_required")

    expect(classification.classification).to eq("merge_train_rebuild_required")
    expect(classification.retryable).to eq(false)
  end

  it "classifies stale merge-train agent rebase checkouts as rebuild-required" do
    run.update!(state: "failed")
    diagnostic(
      "Steps::Base::StepFailed",
      "merge_train_agent_rebase: checkout is on syrus/issue-1, not integration branch syrus/job-bundle-4705; rebuild required"
    ).update!(problem_code: "merge_train_rebuild_required")

    expect(classification.classification).to eq("merge_train_rebuild_required")
    expect(classification.retryable).to eq(false)
  end

  # The agent was launched after its Run had already been ended elsewhere;
  # Syrus's MCP server then refused its calls with an "Unauthorized" that has
  # nothing to do with provider credentials.
  it "classifies a declared ended-run rejection as run_invocation_ended, not an auth problem" do
    run.update!(state: "failed")
    diagnostic("Steps::Base::StepFailed", "agent reported error", problem_code: "run_invocation_ended")

    expect(classification.classification).to eq("run_invocation_ended")
    expect(classification.retryable).to eq(false)
  end

  it "does not read ended-run wording from an undeclared diagnostic message" do
    run.update!(state: "failed")
    diagnostic("Steps::Base::StepFailed", "Unauthorized: invocation token run 4242 ended at 2026-11-19 17:02:11 UTC")

    expect(classification.classification).not_to eq("run_invocation_ended")
  end

  it "classifies unresolved merge-train rebase conflicts separately from generic git corruption" do
    run.update!(state: "failed")
    diagnostic("Steps::Base::StepFailed", "merge_train: rebase for syrus/issue-3 was not completed").update!(problem_code: "merge_train_rebase_conflict")

    expect(classification.classification).to eq("merge_train_rebase_conflict")
    expect(classification.retryable).to eq(false)
  end

  # A member that does not rebase onto the predicted base is a conflict the
  # speculative validation exists to find early, not a corrupt workspace.
  it "classifies a speculative merge-train integration conflict as a rebase conflict" do
    run.update!(state: "failed")
    diagnostic(
      "Steps::Base::StepFailed",
      "speculative_merge_train: could not integrate JOB-9505 cleanly: git rebase __syrus_speculative_merge_train_65905 exited 1"
    ).update!(problem_code: "merge_train_rebase_conflict")

    expect(classification.classification).to eq("merge_train_rebase_conflict")
    expect(classification.retryable).to eq(false)
  end

  it "classifies unresolved agentic merge-train rebases separately from generic git corruption" do
    run.update!(state: "failed")
    diagnostic(
      "Steps::Base::StepFailed",
      "merge_train_agent_rebase: rebase is still in progress; run git rebase --continue until it completes"
    ).update!(problem_code: "merge_train_rebase_conflict")

    expect(classification.classification).to eq("merge_train_rebase_conflict")
    expect(classification.retryable).to eq(false)
  end

  it "prefers the sidecar outcome over max-turns when the tool never registered" do
    run.update!(state: "failed", agent_outcome: "mcp_sidecar_failed", agent_provider: "claude")

    expect(classification.classification).to eq("mcp_sidecar_failure")
    expect(classification.retryable).to eq(true)
  end

  it "does not read sidecar failure wording in log text as a sidecar failure" do
    run.update!(state: "failed", agent_outcome: "error_max_turns")
    JobLog.append!(
      run: run,
      kind: "system",
      chunk: "[mcp_servers] syrus-mcp-sidecar=failed\nNo such tool available: mcp__syrus-mcp-sidecar__submit_summary"
    )

    expect(classification.classification).to eq("agent_max_turns")
  end

  it "does not read max-turns or turn-limit prose as agent_max_turns" do
    run.update!(state: "failed")
    diagnostic("NoMethodError", "the max turns setting and turn limit were mentioned")

    expect(classification.classification).to eq("application_error")
  end

  it "classifies an agent that produced no changes as non-retryable" do
    run.update!(state: "failed", agent_outcome: "no_changes_produced")

    expect(classification).to have_attributes(
      classification: "no_changes_produced",
      retryable: false
    )
  end

  it "classifies the no-changes exception when the outcome was not recorded" do
    run.update!(state: "failed")
    diagnostic("Steps::Base::NoChangesProduced", "agent produced no changes")

    expect(classification.classification).to eq("no_changes_produced")
  end

  it "prefers no changes over routine MCP initialization output" do
    run.update!(state: "failed", agent_outcome: "no_changes_produced")
    diagnostic("Steps::Base::NoChangesProduced", "agent produced no changes")
    JobLog.append!(
      run: run,
      kind: "system",
      chunk: "MCP client received initialize response; server is ready"
    )

    expect(classification.classification).to eq("no_changes_produced")
  end

  it "does not treat routine MCP initialization output as a sidecar failure" do
    run.update!(state: "failed")
    diagnostic("NoMethodError", "undefined method `call' for nil")
    JobLog.append!(
      run: run,
      kind: "system",
      chunk: "MCP client received initialize response; server is ready"
    )

    expect(classification.classification).to eq("application_error")
  end

  it "does not read an initialize-response failure message as an MCP sidecar failure" do
    run.update!(state: "failed")
    diagnostic("AgentInvocation::Error", "failed to decode initialize response")

    expect(classification.classification).to eq("application_error")
  end

  it "classifies validation and user-input failures" do
    run.update!(state: "failed")
    diagnostic("ActiveRecord::RecordInvalid", "Validation failed: Prompt cannot be blank")

    expect(classification.classification).to eq("validation_or_user_error")
  end

  it "classifies GitHub no-commits PR-open failures as retryable checkpoint publication loss" do
    run.step.update!(kind: "pr_open")
    run.update!(state: "failed")
    diagnostic(
      "Octokit::UnprocessableEntity",
      "POST https://api.github.com/repos/tkadauke/syrus/pulls: 422 - Validation Failed: No commits between main and syrus/direct-872"
    )

    result = classification

    expect(result.classification).to eq("pr_open_no_commits_between")
    expect(result.retryable).to eq(true)
  end

  it "no longer reads the retired lost validated-head phrase" do
    run.step.update!(kind: "pr_open")
    run.update!(state: "failed")
    diagnostic(
      "Steps::Base::StepFailed",
      "publication branch syrus/direct-100 has no changes against syrus/direct-99, but workspace HEAD does not contain the validated implementation head; validated_head=abc123, publication_head=def456"
    )

    expect(classification.classification).to eq("application_error")
  end

  it "does not classify the currently unrecoverable validated-head diagnostic as publication recovery" do
    run.step.update!(kind: "pr_open")
    run.update!(state: "failed")
    diagnostic(
      "Steps::Base::StepFailed",
      "the validated implementation head is not available to publish from"
    )

    expect(classification.classification).to eq("application_error")
  end

  it "classifies unmatched application exceptions as application errors" do
    run.update!(state: "failed")
    diagnostic("NoMethodError", "undefined method `call' for nil")

    expect(classification.classification).to eq("application_error")
  end

  it "classifies a missing submit_adversarial_review tool call as retryable" do
    run.step.update!(kind: "adversarial_review")
    run.update!(state: "failed")
    diagnostic("Steps::Base::StepFailed", "agent didn't call submit_adversarial_review", problem_code: "missing_required_tool_call")

    result = classification

    expect(result.classification).to eq("missing_required_tool_call")
    expect(result.retryable).to eq(true)
  end

  it "does not infer a missing tool call from the message of an undeclared failure" do
    run.step.update!(kind: "adversarial_review")
    run.update!(state: "failed")
    diagnostic("Steps::Base::StepFailed", "agent didn't call submit_adversarial_review")

    expect(classification.classification).to eq("application_error")
  end

  it "does not classify the same message shape on an unrelated step kind as missing_required_tool_call" do
    run.step.update!(kind: "implement")
    run.update!(state: "failed")
    diagnostic("Steps::Base::StepFailed", "agent didn't call submit_summary")

    result = classification

    expect(result.classification).not_to eq("missing_required_tool_call")
    expect(result.classification).to eq("application_error")
  end

  # Writing "I could not classify this" over a definite answer loses
  # information, and callers act on the difference. The work engine fails some
  # Runs deliberately -- a workspace it could not reconstruct -- and writes a
  # confident verdict itself; those Runs carry no exception and no agent output,
  # so every branch here misses and the fallback wins. AutoRetryJob
  # re-classifies before acting, so the fallback used to cancel the retry the
  # repair had just scheduled.
  describe "re-deriving a classification that was authored elsewhere" do
    def authored!(classification_name, retryable:, confidence:, inputs: RunFailureClassification.repair_inputs("work_engine_repair:spec"))
      run.update!(state: "failed")
      record = run.reload.run_failure_classification || run.build_run_failure_classification
      record.update!(
        classification: classification_name, retryable: retryable, confidence: confidence,
        reason: "authored by a repair", classified_at: Time.current, classifier_inputs: inputs
      )
      record
    end

    it "keeps a confident verdict when it can find no evidence of its own" do
      authored!("workspace_recovery_failed", retryable: true, confidence: 1.0)

      expect(described_class.classify(run.reload)).to have_attributes(
        classification: described_class::UNCLASSIFIED
      )
      expect(classification).to have_attributes(
        classification: "workspace_recovery_failed", retryable: true, confidence: 1.0
      )
    end

    # Regression: a repair that could not recover a workspace killed a grader
    # mid-run and declared workspace_recovery_failed (retryable). The killed
    # grader's "grader X failed" diagnostic re-classified as a non-retryable
    # grader_failure, and AutoRetryJob's recheck skipped the very retry the
    # repair had scheduled. What the repair did outranks what the Run's text
    # says afterwards.
    it "keeps a repair's verdict even when the Run carries text a branch would match" do
      authored!("workspace_recovery_failed", retryable: true, confidence: 1.0)
      run.step.update_columns(kind: "grader")
      diagnostic("Steps::Base::StepFailed", "grader rspec failed (exit 1)", problem_code: "grader_failure")

      expect(described_class.classify(run.reload)).to have_attributes(classification: "grader_failure", retryable: false)
      expect(classification).to have_attributes(
        classification: "workspace_recovery_failed", retryable: true, confidence: 1.0
      )
      expect(AutoRetryJob.retryability_recheck_skips?(
        retry_kind: "retry_workflow", failure_classification: "workspace_recovery_failed", fresh: classification
      )).to be(false)
    end

    it "keeps a repair's verdict over a Problem the step declared" do
      authored!("workspace_recovery_failed", retryable: true, confidence: 1.0)
      run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed", error_message: "grader rspec failed", problem_code: "grader_failure")

      expect(classification).to have_attributes(classification: "workspace_recovery_failed", retryable: true)
    end

    # Repair rows written before the marker carry only the repair's own keys.
    it "recognizes a repair verdict written before the marker existed" do
      authored!("workspace_recovery_failed", retryable: true, confidence: 1.0,
                inputs: { "workflow_id" => run.workflow.id, "workspace_lifecycle_state" => "storage_lost" })
      run.step.update_columns(kind: "grader")
      diagnostic("Steps::Base::StepFailed", "grader rspec failed (exit 1)", problem_code: "grader_failure")

      expect(classification).to have_attributes(classification: "workspace_recovery_failed", retryable: true)
    end

    # New evidence is the whole reason to re-classify, so for a verdict the
    # classifier itself wrote, a branch that matched still wins however the
    # confidences compare.
    it "replaces its own earlier verdict as soon as there is evidence to read" do
      authored!("timeout", retryable: true, confidence: 1.0, inputs: { "run_state" => "failed", "step_kind" => "implement" })
      run.step.update!(kind: "adversarial_review")
      diagnostic("Steps::Base::StepFailed", "agent didn't call submit_adversarial_review", problem_code: "missing_required_tool_call")

      expect(classification).to have_attributes(
        classification: "missing_required_tool_call", retryable: true
      )
    end

    # Nothing is lost by replacing one guess with another.
    it "replaces an equally unconfident verdict" do
      authored!(described_class::UNCLASSIFIED, retryable: false, confidence: described_class::UNCLASSIFIED_CONFIDENCE,
                inputs: { "run_state" => "failed", "step_kind" => "implement" })

      expect(classification.reason).to include("unclassified application error")
    end
  end

  describe "agent-authored text never decides the outcome" do
    before do
      run.update!(
        state: "failed", agent_provider: "claude", agent_outcome: nil,
        agent_summary: "resolved the merge conflict; 403 Forbidden; can't be blank; nothing to commit",
        agent_pr_title: "Fix merge conflict", agent_pr_body: "cannot be blank, permission denied"
      )
      diagnostic("Steps::Base::StepFailed", "agent exited 1")
    end

    %w[assistant_text tool_result tool_use thinking result plugin_custom_kind].each do |kind|
      it "ignores #{kind} log text" do
        run.run_diagnostic.update!(problem_code: "provider_transient")
        run.job_logs.create!(sequence: 900, kind: kind, chunk: <<~TEXT)
          nothing to commit, working tree clean
          resolved the merge conflict in x.rb
          403 Forbidden
          Permission denied @ rb_sysopen
          Validation failed: Name can't be blank, must be present, pending migration
        TEXT

        result = classification
        expect(result.classification).to eq("provider_transient")
        expect(result.retryable).to eq(true)
      end
    end

    it "still classifies from structured signals" do
      run.update!(agent_outcome: "git_state_corrupt")
      expect(classification.classification).to eq("git_state_corrupt")
    end

    it "classifies git's own empty-commit output from the diagnostic" do
      run.run_diagnostic.update!(error_class: "GitRunner::GitError", error_message: "git commit failed: nothing to commit, working tree clean")
      expect(classification.classification).to eq("empty_commit")
    end

    it "classifies a declared empty_commit Problem without reading any text" do
      run.run_diagnostic.update!(error_class: "Steps::Base::StepFailed", error_message: "commit failed", problem_code: "empty_commit")
      result = classification
      expect(result.classification).to eq("empty_commit")
      expect(result.retryable).to eq(false)
    end

    it "does not read a non-GitError diagnostic message as an empty commit" do
      run.run_diagnostic.update!(error_class: "Steps::Base::StepFailed", error_message: "agent said nothing to commit")
      expect(classification.classification).not_to eq("empty_commit")
    end

    it "classifies a git authentication refusal as auth, not a corrupt workspace" do
      run.run_diagnostic.update!(error_class: "GitRunner::GitError", error_message: "git fetch failed: fatal: Authentication failed for 'https://github.com/a/b.git/'")
      expect(classification.classification).to eq("provider_auth_or_config")
    end

    it "classifies a recorded RecordInvalid as a validation error" do
      run.run_diagnostic.update!(error_class: "ActiveRecord::RecordInvalid", error_message: "Validation failed")
      expect(classification.classification).to eq("validation_or_user_error")
    end
  end
end
