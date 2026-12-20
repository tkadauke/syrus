module K8sCluster
  # Per-cluster authorization for agent-issued (workflow/chat MCP tool)
  # access, mirroring MysqlDbBrowser::AgenticAccess - both delegate their
  # gating logic to the shared Syrus::Host::AgenticConnection concern. Every
  # agentic tool call names a KubernetesCluster id in its params, and this is
  # the single place that resolves it and enforces that cluster's own
  # `agentic_access_enabled` flag before any tool touches the external
  # Kubernetes API server. There is no framework hook to do this at
  # manifest-build time (ChatToolSet/WorkflowToolSet#available_for? only ever
  # sees the surface, never an individual call's params) - so each tool calls
  # this from inside its own #call, mirroring
  # Syrus::Host::McpAuthorizationSupport's find_*! pattern for first-party tools.
  class AgenticAccess
    extend Syrus::Host::AgenticConnection

    class ClusterNotFound < StandardError; end
    class AccessDisabled < StandardError; end
    class WriteAccessDisabled < StandardError; end

    RESOURCE_NAME = "Kubernetes cluster"
    SETTINGS_LOCATION = "K8s Cluster connection settings"

    SAFE_METADATA_FIELDS = %i[
      id
      label
      agentic_access_enabled
      allow_writes
      created_at
      updated_at
    ].freeze

    def self.safe_cluster_metadata(context:)
      clusters = Syrus::Host::KubernetesCluster.where(agentic_access_enabled: true).order(:label, :id).to_a
      clusters.select! { |cluster| coworker_cluster_in_scope?(cluster, context) }
      credentials = ClusterCredential.credentials_by_id_for(clusters)
      clusters.filter_map do |cluster|
        next unless usable_by?(cluster, context, credential: credentials[cluster.credential_store_credential_id])

        {
          id: cluster.id,
          label: cluster.label,
          agentic_access_enabled: cluster.agentic_access_enabled,
          allow_writes: cluster.allow_writes,
          created_at: cluster.created_at.iso8601,
          updated_at: cluster.updated_at.iso8601
        }.slice(*SAFE_METADATA_FIELDS)
      end
    end

    def self.cluster!(id, context: Thread.current[:k8s_cluster_mcp_context])
      cluster = Syrus::Host::KubernetesCluster.find_by(id: id)
      unless cluster && usable_by?(cluster, context, credential: ClusterCredential.credential_for(cluster))
        raise ClusterNotFound, "#{RESOURCE_NAME} #{id.inspect} was not found."
      end
      unless coworker_cluster_in_scope?(cluster, context)
        raise ClusterNotFound, "#{RESOURCE_NAME} #{id.inspect} was not found or is outside the coworker grant scope."
      end

      find_agentic!(
        Syrus::Host::KubernetesCluster, id,
        resource_name: RESOURCE_NAME, settings_location: SETTINGS_LOCATION,
        not_found_error: ClusterNotFound, access_disabled_error: AccessDisabled
      )
    end

    # Second, stricter gate for the write/mutating tools (phase 2):
    # requires both agentic_access_enabled (via .cluster!) and the cluster's
    # own, independent allow_writes opt-in. Raises a distinct error so an
    # agent that finds a read-enabled-but-write-disabled cluster gets an
    # actionable "turn on allow_writes" message instead of the generic
    # AccessDisabled wording, which talks about read access.
    def self.cluster_with_write_access!(id, context: Thread.current[:k8s_cluster_mcp_context])
      cluster = cluster!(id, context: context)
      require_write_access!(cluster, resource_name: RESOURCE_NAME, settings_location: SETTINGS_LOCATION, write_access_disabled_error: WriteAccessDisabled)
    end

    def self.usable_by?(cluster, context, credential:)
      agentic_credential_usable_by?(cluster.credential_store_credential_id, context, credential: credential)
    end

    def self.coworker_cluster_in_scope?(cluster, context)
      return true unless context&.role.in?([ Syrus::Host::AgentRole::COWORKER_CHAT, Syrus::Host::AgentRole::COWORKER ])
      return false if cluster.credential_store_credential_id.blank?

      # A grant with no target scope covers every cluster; a targeted one
      # covers the clusters it names.
      return false unless context.capability_scopes.key?("k8s.read")

      scope = context.capability_scopes["k8s.read"]
      scope.nil? || Array(scope).map(&:to_s).include?(cluster.id.to_s)
    end
  end
end
