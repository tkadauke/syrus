require "rbconfig"
require "uri"

module ContainerExecution
  class CoworkerCapabilityProbe
    include Syrus::Host::WorkerCapabilityProbe

    RUNTIME_TOKEN = "confined_coworker".freeze
    PROVIDERS = %w[CODEX CLAUDE MUSE AGY].freeze
    PROBE_TIMEOUT_SECONDS = 30
    PROBE_SCRIPT = <<~'BASH'.freeze
      set -euo pipefail
      test "$(id -u)" != "0"
      if touch /syrus-confinement-root-write; then
        exit 1
      fi
      while [ "$#" -gt 0 ]; do
        timeout 3 bash -c 'exec 3<>/dev/tcp/$1/$2' _ "$1" "$2"
        shift 2
      done
      if timeout 3 bash -c 'exec 3<>/dev/tcp/1.1.1.1/443'; then
        exit 1
      fi
      if timeout 3 bash -c 'exec 3<>/dev/tcp/169.254.169.254/80'; then
        exit 1
      fi
    BASH

    def self.capability_probes(env: ENV)
      runtime_health = Syrus::Host::RuntimeImages.worker_health
      profile = mount_profile
      [ {
        dimension: "runtime",
        token: RUNTIME_TOKEN,
        diagnostic_key: RUNTIME_TOKEN,
        command: probe_command(env),
        timeout: PROBE_TIMEOUT_SECONDS,
        diagnostics: {
          "confined_coworker_configuration" => configured?(env) ? "complete" : "missing",
          "confined_coworker_missing_settings" => missing_settings(env),
          "confined_coworker_verification" => [ "per_turn_container", "read_only_root", "non_root_user", "proxy_reachability", "default_deny_direct_egress" ],
          "runtime_image" => runtime_health.merge(
            "confinement" => configured?(env),
            "scratch_profile" => profile ? Configuration.chat_agent_mount_profile : "unknown",
            "scratch_executable" => profile.is_a?(MountProfile::ExecutableScratch)
          )
        }
      } ]
    end

    def self.configured?(env)
      missing_settings(env).empty?
    end

    def self.missing_settings(env)
      missing = []
      missing << "image" if Configuration.image.blank?
      missing << "mcp_socket" if Configuration.mcp_socket_path.blank?
      if Configuration.broker?
        missing << "broker_token_file" if Configuration.broker_token_file_contents.blank?
      else
        missing << "docker_command" if Configuration.docker_command_path.blank?
        missing << "docker_transport" unless Configuration.docker_transport_available?
        missing << "mcp_socket_host_path" if Configuration.mcp_socket_path.present? && Configuration.host_path_for(Configuration.mcp_socket_path).blank?
        missing << "host_path_mappings" if Configuration.host_path_mappings.empty?
      end
      missing << "dedicated_network" if Configuration.chat_agent_network.blank?
      missing << "controlled_dns" if Configuration.chat_agent_dns.blank?
      missing << "mount_profile" unless mount_profile
      PROVIDERS.each do |provider|
        policy = EgressPolicy::Base.for(provider.downcase)
        missing << "#{provider.downcase}_proxy" unless env["SYRUS_CONTAINER_EXECUTION_#{provider}_PROXY"].present? && policy&.configured?
      end
      missing
    end

    def self.probe_command(env)
      return [ RbConfig.ruby, "-e", "exit 78" ] unless configured?(env)

      proxy_endpoints = PROVIDERS.map do |provider|
        uri = URI.parse(env.fetch("SYRUS_CONTAINER_EXECUTION_#{provider}_PROXY"))
        [ uri.hostname, uri.port ]
      end
      spec = probe_spec([ "bash", "-c", PROBE_SCRIPT, "probe", *proxy_endpoints.flatten.map(&:to_s) ])
      return [ *Broker.client_command_with_arguments, "--spec-json", JSON.generate(spec) ] if Configuration.broker?

      DockerCli.run_command(spec)
    end

    # The same confinement a chat turn gets, with nothing mounted.
    def self.probe_spec(command)
      limits = { "memory_bytes" => RunSpec.bytes(Configuration.chat_agent_memory).to_i,
                 "nano_cpus" => (Float(Configuration.chat_agent_cpus) * 1_000_000_000).to_i,
                 "cpu_quota" => 0, "cpu_period" => 0, "blkio_weight" => 0,
                 "pids_limit" => Configuration.chat_agent_pids_limit }
      {
        "name" => RunSpec.container_name, "image" => Configuration.image, "command" => command,
        "workdir" => "/", "env" => {}, "user" => Configuration.chat_agent_user, "mounts" => [],
        "tmpfs" => mount_profile.tmpfs.map { |target, options| { "target" => target, "options" => options } },
        "network" => Configuration.chat_agent_network, "dns" => [ Configuration.chat_agent_dns ],
        "labels" => {}, "read_only_root" => true, "seccomp" => Configuration.seccomp_profile.to_s,
        "limits" => limits, "stdin" => ""
      }
    end

    def self.mount_profile = MountProfile::Base.for(Configuration.chat_agent_mount_profile)
  end
end
