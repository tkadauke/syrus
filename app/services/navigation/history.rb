module Navigation
  class History
    def self.snapshot(catalog, favorites)
      rows = NavigationUsage.where(user: catalog.user).recent.to_a
      targets = favorites.index_by { |row| row[:id] }
      missing = rows.map(&:target_id) - targets.keys
      missing.each_slice(Dispatch::MAX) do |ids|
        result = Dispatch.new(catalog, limit: Dispatch::MAX).resolve(ids)
        targets.merge!(result[:targets].index_by { |row| row[:id] })
      end

      now = Time.current
      usage = {}
      recents = []
      rows.sort_by { |row| [ -row.last_visited_at.to_f, -row.id ] }.each do |row|
        target = targets[row.target_id]
        next unless target && target[:owner] == row.owner

        usage[row.target_id] = row.weights(now)
        recents << target if row.last_visited_at && !target[:position]
      end
      { usage:, recents: }
    end
  end
end
