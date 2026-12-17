module ContainerExecution
  module WorkloadPolicy
    class Base
      def self.resolve(request)
        policies.find { |policy| policy.applies_to?(request) }&.new(request)
      end

      def self.policies = [ ChatAgent, Grader ]

      attr_reader :request

      def initialize(request) = @request = request
      def available? = true
      def network = "none"
      def mount_mcp_socket? = false
      def injected_env = {}
      def process_env = request.env
      def forwarded_env = request.env
      def mount_path_for(mount) = mount.mount_path
      def container_workdir(default) = default

      # Toolchains the worker installs outside the workspace (mise's data
      # directory, for one) that a command's environment still points at.
      # Mounted read-only at the same path for policies that opt in.
      def tool_paths = []

      # How the container runs, beyond its mounts and env. Every launcher
      # also drops all capabilities, sets no-new-privileges and runs an init
      # process; the broker enforces those whatever a request says.
      def run_options
        { user: Configuration.grader_user, seccomp: Configuration.seccomp_profile }
      end
    end
  end
end
