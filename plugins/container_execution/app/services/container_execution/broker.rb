require "json"
require_relative "../../../lib/container_execution/exec_client"

module ContainerExecution
  # The worker's view of the execution broker: what it can mount and which
  # networks it allows, so availability is decided before a run starts.
  module Broker
    CLIENT_PATH = File.expand_path("../../../lib/container_execution/exec_client.rb", __dir__).freeze
    INFO_TTL = 60
    FAILURE_TTL = 15

    Info = Data.define(:roots, :networks) do
      def covers?(path)
        expanded = Pathname.new(path.to_s).expand_path
        roots.any? do |root|
          relative = expanded.relative_path_from(Pathname.new(root)).to_s
          relative == "." || !relative.start_with?("..")
        rescue ArgumentError
          false
        end
      end

      def network?(name) = name == "none" || networks.include?(name)
    end

    module_function

    # nil when the broker is not configured or does not answer.
    def info(clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      now = clock.call
      cached = @info
      return cached[:value] if cached && cached[:address] == Configuration.broker_address && now < cached[:expires_at]

      value = fetch_info
      @info = { address: Configuration.broker_address, value: value, expires_at: now + (value ? INFO_TTL : FAILURE_TTL) }
      value
    end

    def reset! = @info = nil

    def fetch_info
      return unless Configuration.broker? && Configuration.broker_token

      connection = ExecClient::Connection.new(Configuration.broker_address, Configuration.broker_token)
      status, body = connection.request("GET", "/v1/info")
      return unless status == 200

      payload = JSON.parse(body.read_all)
      Info.new(roots: Array(payload["roots"]).map(&:to_s), networks: Array(payload["networks"]).map(&:to_s))
    rescue ExecClient::Error, SystemCallError, IOError, JSON::ParserError => e
      Rails.logger.warn("[ContainerExecution::Broker] unavailable at #{Configuration.broker_address}: #{e.class}: #{e.message}")
      nil
    end

    def client_command = [ RbConfig.ruby, CLIENT_PATH ]

    def client_env
      {
        "SYRUS_CONTAINER_EXECUTION_BROKER" => Configuration.broker_address,
        "SYRUS_CONTAINER_EXECUTION_BROKER_TOKEN" => Configuration.broker_token
      }
    end

    # For processes that get no environment from us, such as capability
    # probes: only a token file can reach them.
    def client_command_with_arguments
      return unless Configuration.broker? && Configuration.broker_token_file

      [ *client_command, "--broker", Configuration.broker_address, "--token-file", Configuration.broker_token_file ]
    end
  end
end
