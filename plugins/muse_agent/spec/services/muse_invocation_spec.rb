require "rails_helper"
require_relative "../support/muse_spec_support"
require "tmpdir"
require "open3"

RSpec.describe MuseInvocation do
  include MuseSpecSupport
  include_context "isolated Muse workspace"

  FIXTURE_PATH = File.expand_path("../fixtures/local_mode_echo.jsonl", __dir__)

  def stub_process_runners(lines:, exit_status: 0, export_jsonl: nil, captured: [])
    stub_muse_processes do |kwargs|
      if kwargs[:command][0, 2] == %w[muse exec]
        prompt_path = kwargs[:command][kwargs[:command].index("--prompt-file") + 1]
        kwargs[:prompt_file_content] = File.read(prompt_path)
        rules_path = File.join(kwargs.fetch(:mounts).workdir, "AGENTS.md")
        if File.exist?(rules_path) || File.symlink?(rules_path)
          kwargs[:rules_file_size] = File.size(rules_path)
        end
        kwargs[:rules_file_symlink] = File.symlink?(rules_path)
      end
      captured << kwargs
      if kwargs[:command][0, 2] == %w[muse exec]
        lines.each { |line| kwargs[:on_output_line].call(line) }
        process_result(exit_status: exit_status)
      else
        File.write(flag_value(kwargs[:command], "--out"), export_jsonl) if export_jsonl
        process_result(exit_status: export_jsonl ? 0 : 1)
      end
    end
  end

  def fixture_lines
    File.readlines(FIXTURE_PATH, chomp: true)
  end

  def transcript_types(result)
    result.transcript_jsonl.lines.map { |line| JSON.parse(line).fetch("payload_type") }
  end

  def completed_lines_with(*extra)
    [
      { record_type: "event", payload_type: "run.session.created", payload: { session_id: "muse-session" } }.to_json,
      *extra,
      {
        record_type: "event",
        payload_type: "run.terminal.completed",
        payload: { outcome: "success", turns: 1, final_text: "done", usage: { input_tokens: 2, output_tokens: 3 } }
      }.to_json
    ]
  end

  it "keeps the confined prompt inside the provider home and passes only authorized mounts" do
    captured = []
    policy = Object.new
    stub_process_runners(lines: completed_lines_with, captured: captured)

    Dir.mktmpdir do |root|
      workspace = File.join(root, "workspace")
      muse_home = File.join(root, "muse-home")
      other_workspace = File.join(root, "other-workspace")
      FileUtils.mkdir_p([ workspace, muse_home, other_workspace ])

      described_class.new(
        workspace,
        prompt: "confined prompt",
        api_key: "test-key",
        muse_home: muse_home,
        transcript_policy: :exec_jsonl,
        workload_policy: policy
      ).run

      request = captured.find { |kwargs| kwargs[:command][0, 2] == %w[muse exec] }
      prompt_path = request[:command][request[:command].index("--prompt-file") + 1]
      expect(prompt_path).to start_with("#{muse_home}/")
      expect(request[:prompt_file_content]).to eq("confined prompt")
      expect(request[:workload_policy]).to be(policy)
      expect(request[:mounts].read_write.map(&:host_path)).to contain_exactly(workspace, muse_home)
      expect(request[:mounts].declared_mounts.none? { |mount| mount.include?(other_workspace) }).to be(true)
    end
  end

  # Regression: the prompt directory moved into the Muse home, which nothing
  # created, so a Job or chat's first Muse run failed with ENOENT before Muse
  # started -- every Muse agent step failed for weeks.
  it "creates a Muse home that does not exist yet before writing the prompt into it" do
    captured = []
    stub_process_runners(lines: completed_lines_with, captured: captured)

    Dir.mktmpdir do |root|
      workspace = File.join(root, "workspace")
      FileUtils.mkdir_p(workspace)
      muse_home = File.join(root, "agent_homes", "jobs", "1", "muse")

      result = described_class.new(workspace, prompt: "first run", api_key: "test-key", muse_home: muse_home,
                                              transcript_policy: :exec_jsonl).run

      expect(result).to be_success
      request = captured.find { |kwargs| kwargs[:command][0, 2] == %w[muse exec] }
      expect(request[:prompt_file_content]).to eq("first run")
      expect(request[:command][request[:command].index("--prompt-file") + 1]).to start_with("#{muse_home}/")
    end
  end

  it "delegates to an injected runner with the generated session and options" do
    received = nil
    runner = ->(**kwargs) {
      received = kwargs
      AgentInvocation::Result.new(
        turns: 1,
        exit_status: 0,
        timed_out: false,
        is_error: false,
        outcome: "success",
        final_text: "ok",
        session_id: kwargs[:session_id]
      )
    }

    result = described_class.new(
      muse_workspace,
      prompt: "do it",
      api_key: "muse-secret",
      runner: runner,
      model: "llama-test",
      reasoning_effort: "high",
      max_model_steps: 12,
      transcript_policy: :exec_jsonl
    ).run

    expect(received).to include(
      workspace_path: muse_workspace,
      prompt: "do it",
      api_key: "muse-secret",
      model: "llama-test",
      reasoning_effort: "high",
      max_model_steps: 12,
      transcript_policy: :exec_jsonl
    )
    expect(received[:session_id]).to be_present
    expect(result).to be_success
  end

  it "runs muse exec with prompt file and API key stdin, not secret-bearing argv" do
    captured = []
    stub_process_runners(lines: fixture_lines, captured: captured)

    result = described_class.new(
      muse_workspace,
      prompt: "secret prompt text",
      api_key: "muse-secret",
      session_id: "11111111-2222-4333-8444-555555555555",
      model: "llama-test",
      reasoning_effort: "medium",
      max_model_steps: 7,
      transcript_policy: :exec_jsonl
    ).run

    exec = captured.first
    expect(exec[:command]).to include(
      "muse", "exec",
      "--json",
      "--provider", "meta",
      "--workspace", muse_workspace,
      "--approval-mode", "never",
      "--disable-approval",
      "--trust-workspace",
      "--disable-sandbox",
      "--user-input-auto-resolve",
      "--session-id", "11111111-2222-4333-8444-555555555555",
      "--api-key-stdin",
      "--model", "llama-test",
      "--reasoning-effort", "medium",
      "--max-model-steps", "7"
    )
    expect(exec[:prompt_file_content]).to eq("secret prompt text")
    expect(exec[:stdin_data]).to eq("muse-secret")
    expect(exec[:command].join(" ")).not_to include("muse-secret")
    expect(exec[:command].join(" ")).not_to include("secret prompt text")
    expect(result.session_id).to eq("11111111-2222-4333-8444-555555555555")
  end

  # Untrusted, Muse silently drops the workspace's AGENTS.md (a symlink to
  # CLAUDE.md), its .claude/skills, and agent delegation -- it warns and carries
  # on, so the run succeeds while working without the repo's guide. Production
  # ran this way: "rules file ... exists, but the workspace is untrusted, so it
  # is skipped for this session".
  it "trusts the workspace so its rules and project skills load" do
    captured = []
    stub_process_runners(lines: fixture_lines, captured: captured)

    described_class.new(
      muse_workspace,
      prompt: "do it",
      api_key: "muse-secret",
      transcript_policy: :exec_jsonl
    ).run

    expect(captured.first[:command]).to include("--trust-workspace")
  end

  it "temporarily truncates oversized multibyte AGENTS.md before launch and restores it afterward" do
    events = []
    captured = []

    Dir.mktmpdir("muse-workspace") do |workspace|
      oversized_rules = "€" * 30_000
      File.write(File.join(workspace, "CLAUDE.md"), oversized_rules)
      File.symlink("CLAUDE.md", File.join(workspace, "AGENTS.md"))
      system("git", "-C", workspace, "init", "--quiet")
      system("git", "-C", workspace, "config", "user.email", "spec@example.test")
      system("git", "-C", workspace, "config", "user.name", "Spec")
      system("git", "-C", workspace, "add", "CLAUDE.md", "AGENTS.md")
      system("git", "-C", workspace, "commit", "--quiet", "-m", "rules")

      stub_process_runners(lines: fixture_lines, captured: captured)

      result = described_class.new(
        workspace,
        prompt: "P",
        api_key: "muse-secret",
        transcript_policy: :exec_jsonl,
        log_sink: ->(chunk, **kwargs) { events << [ chunk, kwargs ] }
      ).run

      expect(result).to be_success
      expect(captured.first[:rules_file_size])
        .to be <= described_class::MUSE_RULES_CONTEXT_LIMIT_BYTES
      expect(captured.first[:rules_file_symlink]).to be(false)
      expect(File.symlink?(File.join(workspace, "AGENTS.md"))).to be true
      expect(File.readlink(File.join(workspace, "AGENTS.md"))).to eq("CLAUDE.md")
      expect(File.size(File.join(workspace, "CLAUDE.md"))).to eq(oversized_rules.bytesize)
      status_output, status = Open3.capture2("git", "-C", workspace, "status", "--porcelain")
      expect(status).to be_success
      expect(status_output).to be_empty
      expect(events).to include(a_collection_including(
        a_string_including("[muse rules]", "using a temporary truncated rules file"),
        { kind: "system" }
      ))
    end
  end

  # --yolo would bundle trust, approval, and sandbox behavior together. Keep
  # the flags explicit so a future CLI change does not silently widen what a
  # workflow run is allowed to do.
  it "uses explicit trust, approval, and sandbox flags instead of --yolo" do
    captured = []
    stub_process_runners(lines: fixture_lines, captured: captured)

    described_class.new(
      muse_workspace,
      prompt: "do it",
      api_key: "muse-secret",
      transcript_policy: :exec_jsonl
    ).run

    expect(captured.first[:command]).not_to include("--yolo")
    expect(captured.first[:command]).to include("--trust-workspace")
    expect(captured.first[:command]).to include("--approval-mode", "never", "--disable-approval")
    expect(captured.first[:command]).to include("--disable-sandbox")
  end

  it "disables interactive approval prompts for headless workflow runs" do
    captured = []
    stub_process_runners(lines: fixture_lines, captured: captured)

    described_class.new(
      muse_workspace,
      prompt: "do it",
      api_key: "muse-secret",
      transcript_policy: :exec_jsonl
    ).run

    expect(captured.first[:command]).to include("--approval-mode", "never", "--disable-approval")
  end

  it "disables Muse's nested shell sandbox inside worker containers" do
    captured = []
    stub_process_runners(lines: fixture_lines, captured: captured)

    described_class.new(
      muse_workspace,
      prompt: "do it",
      api_key: "muse-secret",
      transcript_policy: :exec_jsonl
    ).run

    expect(captured.first[:command]).to include("--disable-sandbox")
  end

  it "omits --max-model-steps when max_model_steps is 0" do
    captured = []
    stub_process_runners(lines: fixture_lines, captured: captured)

    described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      session_id: "11111111-2222-4333-8444-555555555555",
      max_model_steps: 0,
      transcript_policy: :exec_jsonl
    ).run

    expect(captured.first[:command]).not_to include("--max-model-steps")
  end

  it "omits --max-model-steps when max_model_steps is nil" do
    captured = []
    stub_process_runners(lines: fixture_lines, captured: captured)

    described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      session_id: "11111111-2222-4333-8444-555555555555",
      max_model_steps: nil,
      transcript_policy: :exec_jsonl
    ).run

    expect(captured.first[:command]).not_to include("--max-model-steps")
  end

  it "parses Local Mode echo-shaped JSONL into the common result shape" do
    events = []
    stub_process_runners(lines: fixture_lines)

    result = described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      session_id: "11111111-2222-4333-8444-555555555555",
      transcript_policy: :exec_jsonl,
      log_sink: ->(chunk, **kwargs) { events << [ chunk, kwargs ] }
    ).run

    expect(result).to be_success
    expect(result.turns).to eq(1)
    expect(result.outcome).to eq("success")
    expect(result.final_text).to eq("Echo: hello from Syrus")
    expect(result.input_tokens).to eq(12)
    expect(result.output_tokens).to eq(5)
    expect(result.cache_read_input_tokens).to eq(3)
    expect(transcript_types(result)).to include("run.terminal.completed")
    expect(events).to include([ "[muse diagnostic] internal echo probe task failed after the assistant response", { kind: "system" } ])
  end

  it "logs payload keys and sanitized payloads for detail-free task failures" do
    events = []
    lines = completed_lines_with(
      { payload_type: "task.lifecycle.failed", payload: { phase: "delegation", secret: "muse-secret" } }.to_json
    )
    stub_process_runners(lines: lines)

    described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      transcript_policy: :exec_jsonl,
      log_sink: ->(chunk, **kwargs) { events << [ chunk, kwargs ] }
    ).run

    diagnostic = events.map(&:first).find { |message| message.start_with?("[muse diagnostic]") }
    expect(diagnostic).to include("payload_keys=phase,secret", '"phase":"delegation"', "[redacted]")
    expect(diagnostic).not_to include("muse-secret")
  end

  it "logs payload keys when completed terminal metrics are absent" do
    events = []
    stub_process_runners(lines: [
      { payload_type: "run.terminal.completed", payload: { outcome: "success", schema_version: 2 } }.to_json
    ])

    described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      transcript_policy: :exec_jsonl,
      log_sink: ->(chunk, **kwargs) { events << [ chunk, kwargs ] }
    ).run

    result_log = events.map(&:first).find { |message| message.start_with?("[muse result]") }
    expect(result_log).to include("payload_keys=outcome,schema_version")
  end

  it "probes the resumed Muse session log for silent-timeout activity" do
    Dir.mktmpdir("muse-home") do |muse_home|
      session_id = "11111111-2222-4333-8444-555555555555"
      session_dir = File.join(muse_home, ".local/share/muse/sessions/2026/10/14", session_id)
      FileUtils.mkdir_p(session_dir)
      session_log = File.join(session_dir, "session.jsonl")
      File.write(session_log, "event\n")
      captured = []
      stub_process_runners(lines: fixture_lines, captured: captured)

      described_class.new(
        muse_workspace,
        prompt: "P",
        api_key: "muse-secret",
        session_id: session_id,
        muse_home: muse_home,
        transcript_policy: :exec_jsonl
      ).run

      probe = captured.first.fetch(:activity_probe)
      expect(probe.call).to eq(File.mtime(session_log))
      # A newly discovered earlier match must not displace the active log.
      other_dir = File.join(muse_home, ".local/share/muse/sessions/2025/01/01", session_id)
      FileUtils.mkdir_p(other_dir)
      other_log = File.join(other_dir, "session.jsonl")
      File.write(other_log, "other")
      FileUtils.touch(other_log, mtime: Time.utc(2025, 1, 1))
      FileUtils.touch(session_log, mtime: Time.utc(2026, 10, 15))
      expect(probe.call).to eq(File.mtime(session_log))
    end
  end

  def run_with_unsafe_id(session_id, policy)
    captured = []
    stub_process_runners(lines: fixture_lines, captured:)
    Dir.mktmpdir do |home|
      result = described_class.new(home, prompt: "P", api_key: "muse-secret", muse_home: home,
        session_id:, transcript_policy: policy).run
      expect(result).to be_success
      expect(flag_value(captured.first.fetch(:command), "--session-id")).to eq(session_id)
      yield result, captured
    end
  end

  it "does not build a session-log glob from an unsafe session id" do
    run_with_unsafe_id("*", :exec_jsonl) do |_result, captured|
      expect(captured.first[:activity_probe]).to be_nil
    end
  end

  # Regression: the pattern accepted "." and "..", which as a path segment
  # climbs a directory, and the transcript export built its file name from
  # the session id without checking it at all.
  [ ".", "..", "../x" ].each do |unsafe|
    it "does not build a session-log glob from the session id #{unsafe.inspect}" do
      run_with_unsafe_id(unsafe, :exec_jsonl) do |_result, captured|
        expect(captured.first[:activity_probe]).to be_nil
      end
    end

    it "does not export a transcript to a path built from the session id #{unsafe.inspect}" do
      run_with_unsafe_id(unsafe, :redacted_export) do |result, captured|
        expect(captured.map { |request| request[:command].first(2) }).not_to include(%w[muse export])
        expect(result.transcript_path).to be_nil
        expect(result.transcript_jsonl.lines(chomp: true)).to eq(fixture_lines)
      end
    end
  end

  it "uses muse export redacted transcripts by default" do
    captured = []
    export_jsonl = "{\"redacted\":true}\n"
    stub_process_runners(lines: fixture_lines, export_jsonl: export_jsonl, captured: captured)

    result = described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      session_id: "11111111-2222-4333-8444-555555555555"
    ).run

    export = captured.find { |request| request[:command].first(2) == %w[muse export] }
    expect(export[:command].first(2)).to eq(%w[muse export])
    expect(flag_value(export[:command], "--session")).to eq("11111111-2222-4333-8444-555555555555")
    expect(export[:command]).to include("--redacted")
    expect(result.transcript_jsonl).to eq(export_jsonl)
    expect(result.transcript_path).to eq(flag_value(export[:command], "--out"))
  end

  it "can request raw muse export explicitly" do
    captured = []
    stub_process_runners(lines: fixture_lines, export_jsonl: "{\"raw\":true}\n", captured: captured)

    described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      session_id: "11111111-2222-4333-8444-555555555555",
      transcript_policy: :raw_export
    ).run

    export = captured.find { |request| request[:command].first(2) == %w[muse export] }
    expect(export.fetch(:command)).not_to include("--redacted")
  end

  it "falls back to exec JSONL when transcript export fails" do
    events = []
    stub_process_runners(lines: fixture_lines, export_jsonl: nil)

    result = described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      session_id: "11111111-2222-4333-8444-555555555555",
      log_sink: ->(chunk, **kwargs) { events << [ chunk, kwargs ] }
    ).run

    expect(result.transcript_path).to be_nil
    expect(transcript_types(result)).to include("assistant.message")
    expect(transcript_types(result)).to include("syrus.transcript.export_failed")
    expect(events).to include([ a_string_including("process_failed", "exec JSONL"), hash_including(kind: "system") ])
  end

  it "falls back to exec JSONL when muse export is unavailable" do
    events = []
    captured = []
    stub_muse_processes do |kwargs|
      captured << kwargs
      if kwargs[:command][0, 2] == %w[muse exec]
        fixture_lines.each { |line| kwargs[:on_output_line].call(line) }
        process_result
      else
        raise Errno::ENOENT, "No such file or directory - muse"
      end
    end

    result = described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      session_id: "11111111-2222-4333-8444-555555555555",
      log_sink: ->(chunk, **kwargs) { events << [ chunk, kwargs ] }
    ).run

    expect(captured.map { |request| request[:command].first(2) }).to include(%w[muse export])
    expect(result).to be_success
    expect(result.transcript_path).to be_nil
    expect(transcript_types(result)).to include("run.terminal.completed")
    expect(events).to include([
      "[muse transcript] export command unavailable; falling back to exec JSONL",
      { kind: "system" }
    ])
  end

  it "maps a missing muse executable to a typed start failure, apart from a failed process" do
    stub_muse_processes { raise Errno::ENOENT, "No such file or directory - muse" }

    result = described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      session_id: "11111111-2222-4333-8444-555555555555",
      transcript_policy: :exec_jsonl
    ).run

    expect(result).not_to be_success
    expect(result.outcome).to eq("process_start_failed")
    expect(result.process_outcome).to eq("process_failed")
    expect(result.session_id).to eq("11111111-2222-4333-8444-555555555555")
    expect(result.final_text).to include("No such file or directory - muse")
    event = JSON.parse(result.transcript_jsonl)
    expect(event).to include("payload_type" => "run.terminal.failed",
      "payload" => include("outcome" => "process_start_failed", "message" => result.final_text))
  end

  it "maps terminal failure events" do
    lines = [
      { record_type: "event", payload_type: "run.terminal.failed", sequence: 1, stream: "stdout", payload: { message: "tool crashed" } }.to_json
    ]
    stub_process_runners(lines: lines)

    result = described_class.new(muse_workspace, prompt: "P", api_key: "muse-secret", transcript_policy: :exec_jsonl).run

    expect(result).not_to be_success
    expect(result.outcome).to eq("run_failed")
    expect(result.final_text).to eq("tool crashed")
  end

  it "captures malformed JSON startup output with a bounded sanitized message" do
    stub_process_runners(lines: [ "not-json muse-secret #{'x' * 5000}" ], exit_status: 1)

    result = described_class.new(muse_workspace, prompt: "P", api_key: "muse-secret", transcript_policy: :exec_jsonl).run

    expect(result).not_to be_success
    expect(result.final_text).to start_with("not-json [redacted]")
    expect(result.final_text).not_to include("muse-secret")
    expect(result.final_text.bytesize).to be <= described_class::STARTUP_ERROR_MAX_BYTES
  end

  it "treats malformed startup output as an error even when the process exits cleanly" do
    stub_process_runners(lines: [ "not-json" ], exit_status: 0)

    result = described_class.new(muse_workspace, prompt: "P", api_key: "muse-secret", transcript_policy: :exec_jsonl).run

    expect(result).not_to be_success
    expect(result.outcome).to eq("error")
    expect(result.final_text).to eq("not-json")
  end

  it "maps process failures when no terminal event is emitted" do
    stub_process_runners(lines: [], exit_status: 42)

    result = described_class.new(muse_workspace, prompt: "P", api_key: "muse-secret", transcript_policy: :exec_jsonl).run

    expect(result).not_to be_success
    expect(result.outcome).to eq("process_failed")
    expect(result.exit_status).to eq(42)
    expect(result.final_text).to include("42")
    expect(JSON.parse(result.transcript_jsonl).fetch("payload")).to include("outcome" => "process_failed", "message" => result.final_text)
  end

  it "appends the inferred process failure after nonterminal structured events" do
    lines = [
      { record_type: "event", payload_type: "run.started", payload: { session_id: "muse-session" } }.to_json
    ]
    stub_process_runners(lines: lines, exit_status: 42)

    result = described_class.new(muse_workspace, prompt: "P", api_key: "muse-secret", transcript_policy: :exec_jsonl).run

    events = result.transcript_jsonl.lines.map { |line| JSON.parse(line) }
    expect(events.map { |event| event.fetch("payload_type") }).to eq([ "run.started", "run.terminal.failed" ])
    expect(result.exit_status).to eq(42)
    expect(events.last.fetch("payload")).to include("outcome" => "process_failed", "message" => a_string_including("42"))
  end

  it "keeps bounded redacted launcher output for a nonzero exit without a terminal event" do
    stub_process_runners(lines: [ "launcher rejected muse-secret #{'x' * 5000}" ], exit_status: 17)

    result = described_class.new(muse_workspace, prompt: "P", api_key: "muse-secret", transcript_policy: :exec_jsonl).run

    expect(result.outcome).to eq("process_failed")
    expect(result.final_text).to start_with("launcher rejected [redacted]")
    expect(result.final_text.bytesize).to be <= described_class::STARTUP_ERROR_MAX_BYTES
    expect(result.transcript_jsonl).not_to include("muse-secret")
    expect(result.transcript_jsonl.bytesize).to be <= described_class::STARTUP_ERROR_MAX_BYTES + 512
  end

  it "retains the primary failure and failed-export evidence when no transcript was emitted" do
    stub_process_runners(lines: [], exit_status: 23, export_jsonl: nil)

    result = described_class.new(muse_workspace, prompt: "P", api_key: "muse-secret").run

    events = result.transcript_jsonl.lines.map { |line| JSON.parse(line) }
    expect(events.map { |event| event.fetch("payload_type") }).to eq([
      "run.terminal.failed",
      "syrus.transcript.export_failed"
    ])
    expect(result.exit_status).to eq(23)
    expect(events.first.fetch("payload")).to include("outcome" => "process_failed", "message" => a_string_including("23"))
    expect(events.second.dig("payload", "message")).to include("process_failed")
  end

  it "maps timeouts when no terminal event is emitted" do
    stub_muse_processes { process_result(exit_status: nil, timed_out: true) }

    result = described_class.new(muse_workspace, prompt: "P", api_key: "muse-secret", transcript_policy: :exec_jsonl).run

    expect(result).not_to be_success
    expect(result.timed_out).to be true
    expect(result.outcome).to eq("timed_out")
    expect(result.process_outcome).to eq("timed_out")
    expect(result.final_text).to be_present
    expect(JSON.parse(result.transcript_jsonl).fetch("payload")).to include("outcome" => "timed_out", "message" => result.final_text)
  end

  it "keeps silent timeouts distinct when no terminal event is emitted" do
    stub_muse_processes { process_result(exit_status: nil, silent_timed_out: true) }

    result = described_class.new(muse_workspace, prompt: "P", api_key: "muse-secret", transcript_policy: :exec_jsonl).run

    expect(result.outcome).to eq("silent_timed_out")
    expect(result.process_outcome).to eq("silent_timed_out")
    expect(result.final_text).to be_present
    expect(JSON.parse(result.transcript_jsonl).fetch("payload")).to include("outcome" => "silent_timed_out", "message" => result.final_text)
  end

  it "keeps operator stops distinct when no terminal event is emitted" do
    stub_muse_processes { process_result(exit_status: nil, operator_killed: true) }

    result = described_class.new(muse_workspace, prompt: "P", api_key: "muse-secret", transcript_policy: :exec_jsonl).run

    expect(result.outcome).to eq("operator_killed")
    expect(result.process_outcome).to eq("operator_killed")
    expect(result.final_text).to be_present
    expect(JSON.parse(result.transcript_jsonl).fetch("payload")).to include("outcome" => "operator_killed", "message" => result.final_text)
  end

  it "maps structured auth codes to the shared provider auth outcome" do
    lines = [
      { record_type: "event", payload_type: "run.terminal.failed", sequence: 1, stream: "stdout", payload: { code: "invalid_api_key", message: "HTTP 401 Unauthorized: invalid api key muse-secret" } }.to_json
    ]
    stub_process_runners(lines: lines)

    result = described_class.new(muse_workspace, prompt: "P", api_key: "muse-secret", transcript_policy: :exec_jsonl).run

    expect(result.outcome).to eq("provider_auth_expired")
    expect(result.final_text).to include("[redacted]")
    expect(result.final_text).not_to include("muse-secret")
  end

  it "does not map auth-looking text or an unlisted code like oauth_scope_missing to an auth outcome" do
    lines = [
      { record_type: "event", payload_type: "run.terminal.failed", sequence: 1, stream: "stdout", payload: { code: "oauth_scope_missing", message: "401 Unauthorized invalid api key" } }.to_json
    ]
    stub_process_runners(lines: lines)

    result = described_class.new(muse_workspace, prompt: "P", api_key: "muse-secret", transcript_policy: :exec_jsonl).run

    expect(result.outcome).to eq("run_failed")
  end

  it "maps context and unknown-session codes to their outcomes" do
    { "context_length_exceeded" => "context_exhausted", "session_not_found" => "session_not_found" }.each do |code, outcome|
      lines = [ { record_type: "event", payload_type: "run.terminal.failed", sequence: 1, stream: "stdout", payload: { code: code, message: "x" } }.to_json ]
      stub_process_runners(lines: lines)

      result = described_class.new(muse_workspace, prompt: "P", api_key: "muse-secret", transcript_policy: :exec_jsonl).run

      expect(result.outcome).to eq(outcome)
    end
  end

  it "does not map usage-limit text to the shared provider usage outcome" do
    lines = [
      { record_type: "event", payload_type: "run.terminal.failed", sequence: 1, stream: "stdout", payload: { message: "weekly usage limit for model llama-test has been exhausted" } }.to_json
    ]
    stub_process_runners(lines: lines)

    result = described_class.new(muse_workspace, prompt: "P", api_key: "muse-secret", transcript_policy: :exec_jsonl).run

    expect(result.outcome).to eq("run_failed")
    expect(result.final_text).to include("weekly usage limit")
  end

  it "maps structured Muse usage-limit fields to the shared provider usage outcome" do
    lines = [
      {
        record_type: "event",
        payload_type: "run.terminal.failed",
        sequence: 1,
        stream: "stdout",
        payload: {
          error_type: "quota_exhausted",
          code: "model_quota_exhausted",
          message: "Muse request failed for model muse-spark-test"
        }
      }.to_json
    ]
    stub_process_runners(lines: lines)

    result = described_class.new(muse_workspace, prompt: "P", api_key: "muse-secret", transcript_policy: :exec_jsonl).run

    expect(result.outcome).to eq("provider_usage_limit")
    expect(result.final_text).to include("Muse request failed")
  end

  it "writes per-home Muse settings with the documented schema_version and complete sidecar entry before exec" do
    captured = []
    Dir.mktmpdir("muse-home") do |muse_home|
      stub_process_runners(lines: completed_lines_with, captured: captured)

      result = described_class.new(
        muse_workspace,
        prompt: "P",
        api_key: "muse-secret",
        transcript_policy: :exec_jsonl,
        muse_home: muse_home,
        mcp_server: {
          "syrus-mcp-sidecar" => {
            command: "/app/bin/syrus-mcp-sidecar",
            args: [ "--run-id", "123" ],
            env: { "RAILS_ENV" => "test", "RAILS_MASTER_KEY" => "secret" }
          }
        }
      ).run

      settings = JSON.parse(File.read(File.join(muse_home, ".config", "muse", "settings.json")))
      expect(result).to be_success
      expect(settings["schema_version"]).to eq(1)
      expect(settings).not_to have_key("mcp_servers")
      expect(settings.dig("mcpServers", "syrus-mcp-sidecar")).to eq(
        "transport" => "stdio",
        "command" => "/app/bin/syrus-mcp-sidecar",
        "args" => [ "--run-id", "123" ],
        "env" => { "RAILS_ENV" => "test", "RAILS_MASTER_KEY" => "secret" },
        "mode" => "required"
      )
      expect(captured.first[:env]).to include("HOME" => muse_home, "XDG_CONFIG_HOME" => File.join(muse_home, ".config"))
    end
  end

  it "writes required Muse mode for absent or true MCP requiredness and optional mode for false" do
    Dir.mktmpdir("muse-home") do |muse_home|
      stub_process_runners(lines: completed_lines_with)

      result = described_class.new(
        muse_workspace,
        prompt: "P",
        api_key: "muse-secret",
        transcript_policy: :exec_jsonl,
        muse_home: muse_home,
        mcp_server: {
          "syrus-chat-sidecar" => {
            command: "/app/bin/syrus-chat-sidecar",
            args: [ "--tier", "essential" ],
            env: {},
            required: true
          },
          "syrus-chat-deferred-sidecar" => {
            command: "/app/bin/syrus-chat-sidecar",
            args: [ "--tier", "deferred" ],
            env: {},
            required: false
          },
          "syrus-workflow-sidecar" => {
            command: "/app/bin/syrus-mcp-sidecar",
            args: [],
            env: {}
          }
        }
      ).run

      settings = JSON.parse(File.read(File.join(muse_home, ".config", "muse", "settings.json")))
      expect(result).to be_success
      expect(settings.fetch("mcpServers")).to include(
        "syrus-chat-sidecar" => include("mode" => "required"),
        "syrus-chat-deferred-sidecar" => include("mode" => "optional"),
        "syrus-workflow-sidecar" => include("mode" => "required")
      )
    end
  end

  # Regression: Muse's settings.json persists in its home, unlike Claude's and
  # Codex's per-run tempfiles, and the writer used to union the new servers
  # with whatever the previous run left behind. An evaluator run contributes
  # `syrus-chat-evaluator-sidecar`, which spawns the sidecar directly instead
  # of through the secret-free proxy and so cannot boot under the scrubbed
  # agent environment. Every ordinary chat turn afterwards inherited it and
  # died with "Required MCP server `syrus-chat-evaluator-sidecar` failed during
  # startup".
  it "replaces servers left by a previous run instead of accumulating them" do
    Dir.mktmpdir("muse-home") do |muse_home|
      config_dir = File.join(muse_home, ".config", "muse")
      FileUtils.mkdir_p(config_dir)
      settings_path = File.join(config_dir, "settings.json")
      File.write(settings_path, JSON.generate(
        "schema_version" => 1,
        "mcpServers" => {
          "syrus-chat-evaluator-sidecar" => {
            "transport" => "stdio",
            "command" => "/app/bin/syrus-chat-sidecar",
            "args" => [ "--tier", "evaluator" ]
          }
        }
      ))
      stub_process_runners(lines: completed_lines_with)

      result = described_class.new(
        muse_workspace,
        prompt: "P",
        api_key: "muse-secret",
        transcript_policy: :exec_jsonl,
        muse_home: muse_home,
        mcp_server: {
          "syrus-chat-sidecar" => { command: "/app/bin/syrus-mcp-proxy", args: [], env: {} },
          "syrus-chat-deferred-sidecar" => { command: "/app/bin/syrus-mcp-proxy", args: [], env: {} }
        }
      ).run

      settings = JSON.parse(File.read(settings_path))
      expect(result).to be_success
      expect(settings.fetch("mcpServers").keys)
        .to contain_exactly("syrus-chat-sidecar", "syrus-chat-deferred-sidecar")
      expect(settings.fetch("mcpServers")).not_to have_key("syrus-chat-evaluator-sidecar")
    end
  end

  it "keeps unrelated top-level settings written by Muse itself" do
    Dir.mktmpdir("muse-home") do |muse_home|
      config_dir = File.join(muse_home, ".config", "muse")
      FileUtils.mkdir_p(config_dir)
      settings_path = File.join(config_dir, "settings.json")
      File.write(settings_path, JSON.generate("schema_version" => 1, "theme" => "dark"))
      stub_process_runners(lines: completed_lines_with)

      described_class.new(
        muse_workspace,
        prompt: "P",
        api_key: "muse-secret",
        transcript_policy: :exec_jsonl,
        muse_home: muse_home,
        mcp_server: { "syrus-mcp-sidecar" => { command: "/app/bin/syrus-mcp-sidecar", args: [], env: {} } }
      ).run

      settings = JSON.parse(File.read(settings_path))
      # Only the server set is authoritative per run; everything else in the
      # file belongs to Muse and must survive.
      expect(settings["theme"]).to eq("dark")
    end
  end

  it "repairs a legacy Syrus-written settings file that is missing schema_version, without crashing" do
    Dir.mktmpdir("muse-home") do |muse_home|
      config_dir = File.join(muse_home, ".config", "muse")
      FileUtils.mkdir_p(config_dir)
      settings_path = File.join(config_dir, "settings.json")
      File.write(settings_path, JSON.generate(
        "mcp_servers" => { "old-sidecar" => { "command" => "/old/syrus-mcp-sidecar" } }
      ))
      stub_process_runners(lines: completed_lines_with)

      result = described_class.new(
        muse_workspace,
        prompt: "P",
        api_key: "muse-secret",
        transcript_policy: :exec_jsonl,
        muse_home: muse_home,
        mcp_server: { "syrus-mcp-sidecar" => { command: "/app/bin/syrus-mcp-sidecar", args: [], env: {} } }
      ).run

      settings = JSON.parse(File.read(settings_path))
      expect(result).to be_success
      expect(settings["schema_version"]).to eq(1)
      expect(settings).not_to have_key("mcp_servers")
      # The legacy entry is dropped rather than carried forward. A stale server
      # from an earlier run is exactly what breaks Muse: it starts every server
      # in the file, and a required one that cannot start fails the whole run.
      expect(settings.fetch("mcpServers").keys).to eq([ "syrus-mcp-sidecar" ])
      expect(settings.dig("mcpServers", "syrus-mcp-sidecar", "command")).to eq("/app/bin/syrus-mcp-sidecar")
    end
  end

  it "replaces a malformed (non-JSON) existing settings file instead of crashing" do
    Dir.mktmpdir("muse-home") do |muse_home|
      config_dir = File.join(muse_home, ".config", "muse")
      FileUtils.mkdir_p(config_dir)
      settings_path = File.join(config_dir, "settings.json")
      File.write(settings_path, "{not valid json")
      stub_process_runners(lines: completed_lines_with)

      result = described_class.new(
        muse_workspace,
        prompt: "P",
        api_key: "muse-secret",
        transcript_policy: :exec_jsonl,
        muse_home: muse_home,
        mcp_server: { "syrus-mcp-sidecar" => { command: "/app/bin/syrus-mcp-sidecar", args: [], env: {} } }
      ).run

      settings = JSON.parse(File.read(settings_path))
      expect(result).to be_success
      expect(settings["schema_version"]).to eq(1)
      expect(settings.dig("mcpServers", "syrus-mcp-sidecar", "command")).to eq("/app/bin/syrus-mcp-sidecar")
    end
  end

  it "preserves unrelated existing settings when rewriting the file" do
    Dir.mktmpdir("muse-home") do |muse_home|
      config_dir = File.join(muse_home, ".config", "muse")
      FileUtils.mkdir_p(config_dir)
      settings_path = File.join(config_dir, "settings.json")
      File.write(settings_path, JSON.generate("schema_version" => 1, "some_unrelated_setting" => "keep-me"))
      stub_process_runners(lines: completed_lines_with)

      described_class.new(
        muse_workspace,
        prompt: "P",
        api_key: "muse-secret",
        transcript_policy: :exec_jsonl,
        muse_home: muse_home,
        mcp_server: { "syrus-mcp-sidecar" => { command: "/app/bin/syrus-mcp-sidecar", args: [], env: {} } }
      ).run

      settings = JSON.parse(File.read(settings_path))
      expect(settings["some_unrelated_setting"]).to eq("keep-me")
    end
  end

  it "keeps the launcher pinned so the scrubbed env cannot re-enable its update check" do
    captured = []
    stub_process_runners(lines: fixture_lines, captured: captured)

    Dir.mktmpdir("syrus-muse-home-") do |muse_home|
      Dir.mktmpdir("muse-workspace") do |workspace|
        described_class.new(
          workspace,
          prompt: "P",
          api_key: "muse-secret",
          transcript_policy: :exec_jsonl,
          muse_home: muse_home
        ).run
      end
    end

    expect(captured.first[:env]).to include("MUSE_NO_AUTO_UPDATE" => "1")
  end

  it "succeeds required MCP checks when Muse reports the required tool as available" do
    lines = completed_lines_with(
      {
        record_type: "event",
        payload_type: "mcp.tools",
        payload: {
          servers: [ { name: "syrus-mcp-sidecar", status: "connected" } ],
          tools: [ "syrus-mcp-sidecar.submit_summary" ]
        }
      }.to_json
    )
    stub_process_runners(lines: lines)

    result = described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      transcript_policy: :exec_jsonl,
      required_mcp_tools: %w[submit_summary]
    ).run

    expect(result).to be_success
  end

  it "succeeds required MCP checks when Muse calls the required tool" do
    lines = completed_lines_with(
      {
        record_type: "event",
        payload_type: "tool.call",
        payload: {
          server: "syrus-mcp-sidecar",
          tool: "submit_test_plan",
          input: { checks: [] },
          id: "tool-1"
        }
      }.to_json
    )
    stub_process_runners(lines: lines)

    result = described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      transcript_policy: :exec_jsonl,
      required_mcp_tools: %w[submit_test_plan]
    ).run

    expect(result).to be_success
  end

  it "succeeds required MCP checks when Muse reports MCP calls as side effect intents" do
    lines = completed_lines_with(
      {
        record_type: "event",
        payload_type: "task.lifecycle.side_effect_intent",
        payload: {
          event: {
            kind: "side_effect_intent",
            operation: "tool:mcp__syrus_mcp_sidecar__submit_visual_review",
            idempotency_key: "tool:call_01a0b71f4d5677b1815603442e606595"
          }
        }
      }.to_json,
      {
        record_type: "event",
        payload_type: "tool.result",
        payload: {
          call_id: "call_01a0b71f4d5677b1815603442e606595",
          correlation_facts: {
            outcome: "success",
            tool_name: "mcp__syrus_mcp_sidecar__submit_visual_review"
          },
          kind: "tool_result",
          text: "Saved."
        }
      }.to_json
    )
    events = []
    stub_process_runners(lines: lines)

    result = described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      transcript_policy: :exec_jsonl,
      required_mcp_tools: %w[submit_visual_review],
      log_sink: ->(chunk, **kwargs) { events << [ chunk, kwargs ] }
    ).run

    expect(result).to be_success
    expect(events).to include([
      "● submit_visual_review",
      {
        kind: "tool_call",
        tool_name: "mcp__syrus_mcp_sidecar__submit_visual_review",
        tool_input: {},
        tool_use_id: "call_01a0b71f4d5677b1815603442e606595"
      }
    ])
    expect(events).to include([
      "  ⎿ Saved.",
      {
        kind: "tool_result",
        tool_name: "mcp__syrus_mcp_sidecar__submit_visual_review",
        tool_result_content: "Saved.",
        tool_result_error: false,
        tool_use_id: "call_01a0b71f4d5677b1815603442e606595"
      }
    ])
  end

  it "extracts real arguments when a native tool call arrives as a side effect intent with args" do
    # Captured from a real `muse exec --json` run: tool call arguments travel
    # under "args" (a JSON-encoded string, matching Muse's own MSP wire
    # schema for `toolCall` items) rather than "input"/"arguments" -- the key
    # the original side_effect_intent handling never checked, which is why
    # every tool row (native tools like bash/read_file and MCP tools alike)
    # rendered "No arguments" even though the call clearly had them.
    lines = completed_lines_with(
      {
        record_type: "event",
        payload_type: "task.lifecycle.side_effect_intent",
        payload: {
          event: {
            kind: "side_effect_intent",
            operation: "tool:bash",
            idempotency_key: "tool:call_01a0b76d6260768d8d8cdca8646e1d33",
            args: { command: "ls -la" }.to_json
          }
        }
      }.to_json
    )
    events = []
    stub_process_runners(lines: lines)

    result = described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      transcript_policy: :exec_jsonl,
      log_sink: ->(chunk, **kwargs) { events << [ chunk, kwargs ] }
    ).run

    expect(result).to be_success
    expect(events).to include([
      "● bash({\"command\":\"ls -la\"})",
      {
        kind: "tool_call",
        tool_name: "bash",
        tool_input: { "command" => "ls -la" },
        tool_use_id: "call_01a0b76d6260768d8d8cdca8646e1d33"
      }
    ])
  end

  it "succeeds required MCP checks when Muse reports MCP calls as committed tool batch effects" do
    lines = completed_lines_with(
      {
        record_type: "event",
        payload_type: "tool_batch.effect.committed",
        payload: {
          effects: [
            {
              operation: "tool:mcp__syrus_mcp_sidecar__submit_summary",
              idempotency_key: "tool:call_01a0b76d6260768d8d8cdca8646e1d32",
              input: { pr_title: "Add provider override", pr_body: "Body", summary: "Summary" }
            }
          ]
        }
      }.to_json
    )
    events = []
    stub_process_runners(lines: lines)

    result = described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      transcript_policy: :exec_jsonl,
      required_mcp_tools: %w[submit_summary],
      log_sink: ->(chunk, **kwargs) { events << [ chunk, kwargs ] }
    ).run

    expect(result).to be_success
    expect(events).to include(a_collection_including(
      a_string_including("submit_summary"),
      {
        kind: "tool_call",
        tool_name: "mcp__syrus_mcp_sidecar__submit_summary",
        tool_input: { "pr_title" => "Add provider override", "pr_body" => "Body", "summary" => "Summary" },
        tool_use_id: "call_01a0b76d6260768d8d8cdca8646e1d32"
      }
    ))
  end

  it "succeeds required MCP checks when Muse reports real tool batch records" do
    lines = completed_lines_with(
      {
        record_type: "event",
        payload_type: "tool_batch.effect.started",
        payload: {
          kind: "tool_batch_effect",
          record: {
            call_id: "call_01a0b76d6260768d8d8cdca8646e1d32",
            tool_name: "mcp__syrus_mcp_sidecar__submit_summary",
            kind: "started"
          }
        }
      }.to_json
    )
    events = []
    stub_process_runners(lines: lines)

    result = described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      transcript_policy: :exec_jsonl,
      required_mcp_tools: %w[submit_summary],
      log_sink: ->(chunk, **kwargs) { events << [ chunk, kwargs ] }
    ).run

    expect(result).to be_success
    expect(events).to include(a_collection_including(
      a_string_including("submit_summary"),
      {
        kind: "tool_call",
        tool_name: "mcp__syrus_mcp_sidecar__submit_summary",
        tool_input: {},
        tool_use_id: "call_01a0b76d6260768d8d8cdca8646e1d32"
      }
    ))
  end

  it "succeeds required MCP checks when Muse commits assistant tool calls" do
    lines = completed_lines_with(
      {
        record_type: "event",
        payload_type: "assistant_tool_calls_committed",
        payload: {
          records: [
            {
              call_id: "call_01a0b76d6260768d8d8cdca8646e1d32",
              tool_name: "mcp__syrus_mcp_sidecar__submit_summary",
              input: { pr_title: "Add provider override", pr_body: "Body", summary: "Summary" }
            }
          ]
        }
      }.to_json,
      {
        record_type: "event",
        payload_type: "tool_result_batch_committed",
        payload: {
          records: [
            {
              call_id: "call_01a0b76d6260768d8d8cdca8646e1d32",
              tool_name: "mcp__syrus_mcp_sidecar__submit_summary",
              text: "Saved."
            }
          ]
        }
      }.to_json
    )
    events = []
    stub_process_runners(lines: lines)

    result = described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      transcript_policy: :exec_jsonl,
      required_mcp_tools: %w[submit_summary],
      log_sink: ->(chunk, **kwargs) { events << [ chunk, kwargs ] }
    ).run

    expect(result).to be_success
    expect(events).to include(a_collection_including(
      "  ⎿ Saved.",
      {
        kind: "tool_result",
        tool_name: "mcp__syrus_mcp_sidecar__submit_summary",
        tool_result_content: "Saved.",
        tool_result_error: false,
        tool_use_id: "call_01a0b76d6260768d8d8cdca8646e1d32"
      }
    ))
  end

  it "fails required MCP checks when Muse never exposes required tools" do
    events = []
    captured = []
    lines = completed_lines_with(
      {
        record_type: "event",
        payload_type: "mcp.tools",
        payload: {
          servers: [ { name: "syrus-mcp-sidecar", status: "connected" } ],
          tools: [ "syrus-mcp-sidecar.read_live_state" ]
        }
      }.to_json
    )
    stub_process_runners(lines: lines, captured: captured)

    result = described_class.new(
      muse_workspace,
      prompt: "P",
      api_key: "muse-secret",
      transcript_policy: :exec_jsonl,
      required_mcp_tools: %w[submit_summary],
      log_sink: ->(chunk, **kwargs) { events << [ chunk, kwargs ] }
    ).run

    expect(result).not_to be_success
    expect(result.outcome).to eq("mcp_sidecar_failed")
    expect(captured.first[:stop_requested].call).to be true
    expect(events).to include([
      "[mcp_required] syrus-mcp-sidecar=connected; required tools missing from Muse tool inventory: submit_summary",
      { kind: "system" }
    ])
  end

  it "does not leak secrets through argv, result text, or logs" do
    captured = []
    events = []
    lines = [
      "startup failed for muse-secret"
    ]
    stub_process_runners(lines: lines, exit_status: 1, captured: captured)

    result = described_class.new(
      muse_workspace,
      prompt: "prompt with private content",
      api_key: "muse-secret",
      transcript_policy: :exec_jsonl,
      log_sink: ->(chunk, **kwargs) { events << [ chunk, kwargs ] }
    ).run

    expect(captured.first[:command].join(" ")).not_to include("muse-secret")
    expect(captured.first[:command].join(" ")).not_to include("prompt with private content")
    expect(result.final_text).not_to include("muse-secret")
    expect(events.join("\n")).not_to include("muse-secret")
  end

  # Optional CI smoke test: the Ruby specs above are deterministic and don't
  # depend on the muse binary being installed. When it IS available, also
  # confirm the real binary accepts the settings file we generate -- this is
  # what actually caught the original bug (`missing field schema_version`),
  # which no amount of pure-Ruby JSON parsing coverage would have caught on
  # its own. Keep it out of focused/review runs so the external CLI does not
  # make touched unit specs look flaky.
  if system("which muse >/dev/null 2>&1")
    it "produces a settings.json the installed muse binary does not reject as malformed", :ci_only do
      Dir.mktmpdir("muse-home") do |muse_home|
        Dir.mktmpdir("muse-workspace") do |workspace|
          stub_process_runners(lines: completed_lines_with)
          result = described_class.new(
            workspace, prompt: "P", api_key: "muse-secret", muse_home:, transcript_policy: :exec_jsonl,
            mcp_server: { "syrus-mcp-sidecar" => { command: "/bin/echo", args: [ "hi" ], env: {} } }
          ).run
          expect(result).to be_success

          prompt_path = File.join(workspace, "prompt.txt")
          File.write(prompt_path, "say hi, then stop")
          env = {
            "HOME" => muse_home,
            "XDG_CONFIG_HOME" => File.join(muse_home, ".config"),
            "MUSE_NO_AUTO_UPDATE" => "1"
          }

          settings = JSON.parse(File.read(File.join(muse_home, ".config", "muse", "settings.json")))
          expect(settings).to include("mcpServers")
          expect(settings).not_to include("mcp_servers")

          _stdout, stderr, = Open3.capture3(
            env, "muse", "exec", "--json", "--provider", "echo", "--workspace", workspace,
            "--approval-mode", "never", "--disable-approval", "--disable-sandbox", "--prompt-file", prompt_path
          )

          expect(stderr).not_to include("malformed settings file")
          expect(stderr).not_to include("missing field `schema_version`")
        end
      end
    end
  end
end
