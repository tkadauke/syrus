module K8sCluster
  class NavigationProvider
    include Syrus::Host::Navigation

    MAX_CANDIDATES = 40
    MATCH_KINDS = %w[exact prefix fuzzy].freeze
    ENTITY = "k8s_cluster.cluster"

    def self.navigation
      { key: "clusters", owns: [ "entity:#{ENTITY}" ], routes: [ "/k8s_clusters/:id" ], minQueryLength: 1 }
    end

    def self.available?(user)
      user&.admin? && Syrus::Host::Current.delegated_repository_ids.nil? && K8sCluster.enabled?
    end

    def self.search(query, context)
      return [] unless available?(context.user) && !context.cancelled?
      return [] if query.blank?

      # INSTR treats wildcard characters literally on both SQLite and MySQL.
      term = query.strip
      rank = Arel.sql(
        "CASE WHEN LOWER(label) = LOWER(?) THEN 0 WHEN INSTR(LOWER(label), LOWER(?)) = 1 THEN 1 ELSE 2 END",
        term, term
      )
      # Allow room to discard unsafe labels before applying a smaller result limit.
      candidates = Syrus::Host::KubernetesCluster.where("INSTR(LOWER(label), LOWER(?)) > 0", term)
        .order(rank, :label, :id).limit(MAX_CANDIDATES).pluck(:id, :label, rank)
      candidates.filter_map do |id, label, priority|
        next unless safe_label?(label)

        { id: Syrus::Host::Navigation.entity(ENTITY, id), matchKind: MATCH_KINDS.fetch(priority) }
      end.first(context.limit)
    end

    def self.resolve(ids, context)
      return [] unless available?(context.user) && !context.cancelled?

      numbers = ids.first(context.limit).filter_map { |key| key[/\Aentity:k8s_cluster\.cluster:([1-9]\d{0,18})\z/, 1] }
      # Loading whole records would initialize and decrypt credentials.
      Syrus::Host::KubernetesCluster.where(id: numbers).pluck(:id, :label).filter_map do |id, label|
        next unless safe_label?(label)

        { id: Syrus::Host::Navigation.entity(ENTITY, id), title: label, category: "all",
          url: "/k8s_clusters/#{id}", icon: "server",
          parentId: Syrus::Host::Navigation.page("k8s_cluster.clusters"),
          breadcrumbs: [ I18n.t("k8s_cluster.navigation.parent") ],
          subtitle: I18n.t("k8s_cluster.navigation.cluster", id:) }
      end
    end

    # Labels are free text. Omit pasted connection URLs, addresses and credential blocks.
    def self.safe_label?(label)
      return false if label.blank? || label.match?(%r{[[:cntrl:]/@:=\\]})
      # Pasted command options can carry opaque values. Bootstrap tokens also stand alone.
      return false if label.match?(/(?:\A|[[:space:]])--[a-z]|\b[a-z0-9]{6}\.[a-z0-9]{16}\b/i)

      !label.match?(/\b(?:\d{1,3}\.){3}\d{1,3}\b|-----BEGIN|\bBearer\s+|\beyJ[\w-]+\.[\w-]+\.[\w-]+/i)
    end
    private_class_method :safe_label?
  end
end
