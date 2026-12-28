module DataInvariants
  # Selection is independent of the order in which the keyset visits rows.
  class Incremental
    MIN = -(2**63)
    MAX = 2**63 - 1

    class AppendOnly < Incremental
      def types = [ :integer ]

      def capture(_time)
        row = yield "SELECT MAX(#{@columns.first}) AS high_key FROM (#{@sql}) AS cursor_source"
        value = row.fetch("high_key")
        validate!([ value ]) unless value.nil?
        [ value ] unless value.nil?
      end

      def lower(previous)
        return unless previous
        return previous if @overlap.zero?

        [ [ MIN, previous.first - @overlap ].max ]
      end

      def comparison = @overlap.zero? ? ">" : ">="
    end

    class UpdatedAt < Incremental
      def types = [ :timestamp, :integer ]

      # Include every tie at the database clock tick. Replay the entire
      # lower tick as well, even if a late writer has a smaller identity.
      def capture(time) = [ time.iso8601(6), MAX ]

      def lower(previous)
        [ (Time.iso8601(previous.first) - @overlap).utc.iso8601(6), MIN ] if previous
      end

      def comparison = ">="
    end

    def self.build(cursor, sql)
      strategy = { "append_only" => AppendOnly, "updated_at" => UpdatedAt }[cursor["strategy"]]
      raise RuleDefinition::InvalidCursor unless strategy

      strategy.new(cursor, sql)
    end

    def initialize(cursor, sql)
      @sql = sql
      @columns = cursor["columns"]
      @overlap = cursor.fetch("overlap", 0)
      cadence = cursor.fetch("reconcile_interval_seconds", 1)
      raise RuleDefinition::InvalidCursor unless (cursor.keys - %w[strategy columns overlap reconcile_interval_seconds]).empty? &&
        Integer === cadence && cadence.between?(1, MAX) &&
        Integer === @overlap && @overlap.between?(0, MAX) &&
        ColumnNames.valid?(@columns) && @columns.map(&:downcase).uniq.size == types.size && @columns.size == types.size
    end

    def validate!(values)
      values.zip(types).each do |value, type|
        raise Database::Rejected if value.nil? || (Integer === value && !value.between?(MIN, MAX))
        Database::Bind.new(type: type, value: value)
      end
    rescue Database::Rejected
      raise RuleSample::InvalidCursor
    end

    def bounded(lower, upper)
      keys = @columns.map { |name| "cursor_rows.#{name}" }
      tuple = "(#{keys.join(', ')})"
      markers = "(#{Array.new(keys.size, '?').join(', ')})"
      conditions = []
      conditions << "#{tuple} #{comparison} #{markers}" if lower
      conditions << (upper ? "#{tuple} <= #{markers}" : "1 = 0")
      # A NULL cursor must fail validation instead of disappearing in WHERE.
      nulls = keys.map { |key| "#{key} IS NULL" }.join(" OR ")
      sql = "SELECT * FROM (#{@sql}) AS cursor_rows WHERE #{nulls} OR (#{conditions.join(' AND ')})"
      binds = [ lower, upper ].compact.flat_map do |bound|
        types.zip(bound).map do |type, value|
          Database::Bind.new(type: type, value: type == :timestamp ? Time.iso8601(value) : value)
        end
      end
      [ sql, binds ]
    end
  end
end
