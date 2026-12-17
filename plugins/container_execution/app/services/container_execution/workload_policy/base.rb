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
      def extra_run_args = []
      def mount_mcp_socket? = false
      def mount_tool_paths? = false
      def injected_env = {}
      def process_env = request.env
      def forwarded_env = request.env
      def mount_path_for(mount) = mount.mount_path
      def container_workdir(default) = default
    end
  end
end
