require "tmpdir"

module ProviderProbes
  class Request
    SERVER_NAME = "syrus-provider-probe".freeze
    TOOL_NAME = "complete_provider_probe".freeze
    TIMEOUT = 2.minutes
    PROMPT = "Call the complete_provider_probe MCP tool once with exactly the arguments supplied below. Do not call any other tool.".freeze

    def initialize(probe:, runner: RunJob.agent_runner, account: probe.user.default_provider_account(probe.provider))
      @account = account
      @probe = probe
      @runner = runner
    end

    def invoke(provider_class)
      Dir.mktmpdir("syrus-provider-probe") do |workspace|
        arguments = { "nonce" => SecureRandom.hex(12), "value" => "syrus-provider-probe" }
        output_path = File.join(workspace, "tool-call.json")
        result = provider_class.invoke_one_shot(
          workspace_path: workspace,
          user: probe.user,
          provider_account: @account,
          runner: runner,
          scope: "provider-probes",
          prompt: "#{PROMPT}\n#{JSON.generate(arguments)}",
          log_sink: ->(*, **) { },
          timeout: TIMEOUT,
          max_turns: 2,
          mcp_servers: mcp_servers(output_path)
        )
        ResultMapper.call(invocation: result, tool_call: read_tool_call(output_path), expected_arguments: arguments)
      end
    rescue AgentProviders::ConfigurationError => error
      ResultMapper::Result.new(code: "start_failed", provider_error_code: "provider_not_configured", details: { "error_class" => error.class.name })
    rescue Errno::ENOENT, Errno::EACCES => error
      ResultMapper::Result.new(code: "start_failed", provider_error_code: structured_start_error(error), details: { "error_class" => error.class.name })
    rescue StandardError => error
      ResultMapper::Result.new(code: "provider_error", provider_error_code: "invocation_exception", details: { "error_class" => error.class.name })
    end

    private

    attr_reader :probe, :runner

    def mcp_servers(output_path)
      {
        SERVER_NAME => {
          command: Rails.root.join("bin/provider-probe-mcp").to_s,
          args: [ output_path ],
          env: { "PATH" => ENV["PATH"] }
        }
      }
    end

    def read_tool_call(path)
      JSON.parse(File.read(path)) if File.file?(path)
    rescue JSON::ParserError
      nil
    end

    def structured_start_error(error)
      return "executable_not_found" if error.is_a?(Errno::ENOENT)
      return "permission_denied" if error.is_a?(Errno::EACCES)

      "unknown_start_failure"
    end
  end
end
