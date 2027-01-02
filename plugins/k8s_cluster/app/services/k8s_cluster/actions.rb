module K8sCluster
  class Actions
    KEY = "clusters"
    TARGETED = %w[edit remove test namespace pods logs events].freeze

    def self.discover(context)
      return {} unless NavigationProvider.available?(context.user)

      rows = { "add" => true }
      scope = Syrus::Host::KubernetesCluster
      current = context.current
      if current&.dig(:type) == "cluster"
        return rows unless current[:id].match?(/\A[1-9]\d*\z/)

        revision = scope.where(id: current[:id]).pick(:updated_at)
        return rows unless revision && revision.utc.iso8601(6) == current[:revision]

        focus = context.focus
        rows["copy"] = true if focus&.dig(:type) == "cluster_resource" && focus[:revision].start_with?("#{current[:id]}/")
      elsif !scope.exists?
        return rows
      end
      rows.merge(TARGETED.index_with(true))
    end

    def self.lookup(key, query, context)
      return [] unless TARGETED.include?(key) && NavigationProvider.available?(context.user)

      Syrus::Host::KubernetesCluster.where("INSTR(LOWER(label), LOWER(?)) > 0", query.strip)
        .order(:label, :id).limit(context.limit).pluck(:id, :label, :updated_at).filter_map do |id, label, updated|
          next if context.cancelled? || !NavigationProvider.safe_label?(label)

          { type: "cluster", id: id.to_s, revision: updated.utc.iso8601(6), label: "#{label} · ##{id}" }
        end
    end
  end
end
