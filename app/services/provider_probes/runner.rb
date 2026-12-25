require "tmpdir"

module ProviderProbes
  # Runs one ProviderProbe on this worker: starts the provider through its own
  # `probe` hook with a tiny fixed prompt and a probe-only MCP server, reads
  # which tool calls that server recorded, and stores the typed verdict. No Job,
  # Workflow, Step or Run exists for any of it.
  class Runner
    SERVER_NAME = "syrus-provider-probe".freeze
    TOOL_NAME = "record_probe_token".freeze
    TIMEOUT_SECONDS = 180
    MAX_TURNS = 5
    UNSUPPORTED_CODE = "probe_unsupported".freeze
    CRASHED_CODE = "probe_crashed".freeze

    def initialize(probe, runner: RunJob.agent_runner, sidecar: Rails.root.join("bin/provider-probe-sidecar").to_s)
      @probe = probe
      @runner = runner
      @sidecar = sidecar
    end

    def call
      return unless @probe.start!

      Dir.mktmpdir("syrus-provider-probe-capture") do |capture_dir|
        capture_path = File.join(capture_dir, "calls.jsonl")
        File.write(capture_path, "")
        expected = { "token" => SecureRandom.hex(8) }
        outcome = start_provider(request_for(capture_path, expected))
        finish(outcome, read_calls(capture_path), expected)
      end
    rescue StandardError => e
      @probe.complete!(result: "provider_error", code: CRASHED_CODE, details: { "error_class" => e.class.name })
    end

    private

    def request_for(capture_path, expected)
      Syrus::Host::ProviderProbes::Request.new(
        prompt: prompt(expected.fetch("token")),
        mcp_servers: { SERVER_NAME => { command: @sidecar, args: [ "--capture", capture_path ], required: true } },
        timeout: TIMEOUT_SECONDS,
        max_turns: MAX_TURNS
      )
    end

    def prompt(token)
      "Call the #{TOOL_NAME} tool from the #{SERVER_NAME} MCP server exactly once with the argument " \
        "token set to \"#{token}\". Do nothing else, then stop."
    end

    def start_provider(request)
      klass = AgentProviders.for(@probe.provider)
      user = @probe.requested_by
      Dir.mktmpdir("syrus-provider-probe") do |workspace|
        klass.probe(request, workspace_path: workspace, user: user, runner: @runner, log_sink: ->(*, **) { },
                             provider_account: user.default_provider_account(klass.provider_key))
      end
    rescue AgentProviders::ConfigurationError
      Syrus::Host::ProviderProbes.not_configured_outcome
    end

    def read_calls(capture_path)
      File.readlines(capture_path).filter_map do |line|
        JSON.parse(line)
      rescue JSON::ParserError
        nil
      end
    end

    def finish(outcome, calls, expected)
      unless outcome
        return @probe.complete!(result: "provider_error", code: UNSUPPORTED_CODE, details: { "tool_calls" => calls.size })
      end

      verdict = Classifier.call(outcome: outcome, calls: calls, expected: expected)
      @probe.complete!(result: verdict.result, code: verdict.code, details: details(outcome, calls))
    end

    def details(outcome, calls)
      {
        "tool_calls" => calls.size,
        "outcome" => outcome.outcome,
        "exit_status" => outcome.exit_status,
        "process_outcome" => outcome.process_outcome,
        "timed_out" => outcome.timed_out
      }
    end
  end
end
