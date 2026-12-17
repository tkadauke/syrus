module ContainerExecution
  module WorkloadPolicy
    class Grader < Base
      def self.applies_to?(request) = request.kind.to_s == "grader"
      def mount_mcp_socket? = true
      def tool_paths = Configuration.read_only_tool_paths
    end
  end
end
