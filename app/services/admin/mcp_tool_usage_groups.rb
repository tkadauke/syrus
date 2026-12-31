module Admin
  # One grouped read of a window of McpToolUsage rows, from which the admin
  # MCP tool usage page rolls up every breakdown it shows: the totals, tool x
  # server, surface, provider, server, sidecar mode, authority, and the
  # custom-card gap ranking.
  #
  # Each breakdown used to be its own aggregate query. MySQL answers every
  # one of them with a scan of the whole table, because a week matches a
  # large share of it and no index holds the grouped columns plus `error`, so
  # the page paid for a dozen full scans. Grouping by every dimension at once
  # costs one scan, and a week of production traffic is a few hundred groups,
  # cheap to roll up in Ruby. Prefer adding a dimension or aggregate here over
  # adding another query to the page.
  class McpToolUsageGroups
    DIMENSIONS = %i[normalized_tool_name server_name surface provider sidecar_mode authority].freeze

    Group = Data.define(*DIMENSIONS, :calls, :errors, :result_bytes, :last_used_at)

    class << self
      def load(usages)
        rows = usages.group(*DIMENSIONS).pluck(*DIMENSIONS, *aggregate_columns)
        new(rows.map { |row| group_from(row) })
      end

      private

      def aggregate_columns
        table = McpToolUsage.quoted_table_name
        [
          "COUNT(*)",
          "SUM(CASE WHEN #{table}.error THEN 1 ELSE 0 END)",
          "COALESCE(SUM(#{table}.result_bytes), 0)",
          "MAX(COALESCE(#{table}.completed_at, #{table}.started_at, #{table}.created_at))"
        ].map { |sql| Arel.sql(sql) }
      end

      def group_from(row)
        dimensions = DIMENSIONS.zip(row.first(DIMENSIONS.length)).to_h
        calls, errors, result_bytes, last_used_at = row.drop(DIMENSIONS.length)
        Group.new(
          **dimensions,
          calls: calls.to_i,
          errors: errors.to_i,
          result_bytes: result_bytes.to_i,
          last_used_at: utc_time(last_used_at)
        )
      end

      # MySQL returns the MAX() of a datetime as a Time, SQLite as a string.
      def utc_time(value)
        return if value.blank?
        return value.utc if value.respond_to?(:utc)

        Time.find_zone!("UTC").parse(value.to_s)
      rescue ArgumentError
        nil
      end
    end

    def initialize(groups)
      @groups = groups.freeze
    end

    def select(&)
      self.class.new(groups.select(&))
    end

    def reject(&)
      self.class.new(groups.reject(&))
    end

    def totals
      { calls: groups.sum(&:calls), errors: groups.sum(&:errors) }
    end

    def distinct(dimension)
      groups.map(&dimension).uniq
    end

    # One row per distinct combination of `dimensions`, like a GROUP BY over
    # those columns of the underlying rows: the dimension values, then calls,
    # errors, result bytes, the latest use, and the distinct non-blank server
    # names.
    def rollup(*dimensions)
      groups.group_by { |group| dimensions.map { |dimension| group.public_send(dimension) } }.map do |values, members|
        dimensions.zip(values).to_h.merge(
          calls: members.sum(&:calls),
          errors: members.sum(&:errors),
          result_bytes: members.sum(&:result_bytes),
          last_used_at: members.filter_map(&:last_used_at).max,
          server_names: members.map(&:server_name).reject(&:blank?).uniq.sort
        )
      end
    end

    private

    attr_reader :groups
  end
end
