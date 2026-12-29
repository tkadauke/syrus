module DataInvariants
  class RuleSample
    class Invalid < Database::Rejected; end

    class InvalidCursor < Invalid; end
    class Truncated < Invalid; end

    def self.verify!(definition, database)
      passes = Array.new(2) { new(definition, database) }
      source = database.verify(definition.query_sql, binds: definition.query_binds,
        timeout_ms: definition.evaluation.fetch("timeout_ms"), on_columns: ->(fields, pass) { passes.fetch(pass).columns!(fields) }) do |row, pass|
        passes.fetch(pass).add!(row)
      end
      raise Invalid unless passes.all?(&:columns_checked?) && passes.first.identities == passes.last.identities
      raise Invalid if definition.keyset && passes.first.identities.to_a != passes.last.identities.to_a
      raise Invalid unless Database::Source === source

      [ passes.first.types, source ]
    end

    attr_reader :identities, :types, :last_key, :more

    def initialize(definition, database, previous_cursor: nil, after: nil, targeted: false,
      max_rows: definition.page_size, max_bytes: definition.evaluation.fetch("max_bytes"))
      config = definition.evaluation
      @database = database
      @last_key = after
      @keyset = definition.keyset unless targeted
      @identity = RuleDefinition.identity_keys(config)
      @cursor = config.dig("cursor", "columns") || []
      @columns = @identity | config.fetch("evidence_columns") | @cursor
      @max_rows = max_rows
      @remaining = max_bytes
      @identities = Set.new
      @incremental = definition.incremental
      if config["cursor"] && !@incremental
        @cursor_binds = definition.cursor_binds
        @previous = @cursor_binds.map(&:value)
        @previous = nil if @previous.all?(&:nil?)
        if previous_cursor
          @previous = @cursor_binds.zip(previous_cursor).map do |bind, value|
            decoder = RuleDefinition::DECODERS[bind.type.to_s]
            decoder ? decoder.call(value) : value
          end
        end
      end
    end

    def columns!(fields)
      raise Invalid unless fields.sort == @columns.sort
      @page_rows = 0
      @more = false
      @checked = true
    end

    def columns_checked? = @checked

    def add!(row)
      raise Invalid unless columns_checked? && row.keys.sort == @columns.sort
      # Every keyset query reads one extra key to catch ties across the
      # boundary. Leave it out of the budget, cursor and sampled identities.
      if @keyset && @page_rows == @keyset.size
        raise Truncated if @more

        @keyset.advance(row, @last_key)
        @more = true
        return nil
      end

      raise Truncated if identities.size >= @max_rows
      raise Truncated if row.values.any? { |value| String === value && value.bytesize > @remaining }
      bytes = row.to_json.bytesize
      @remaining -= bytes
      raise Truncated if @remaining.negative?

      @last_key = @keyset.advance(row, @last_key) if @keyset
      key = row.values_at(*@identity)
      raise Invalid unless key.all? { |value| Integer === value || (String === value && value.present?) }
      row_types = key.map { |value| value.class.name }
      @types ||= row_types
      raise Invalid unless row_types == types && identities.add?(key)
      check_cursor!(row) unless @cursor.empty?
      @page_rows += 1
      bytes
    end

    private

    def check_cursor!(row)
      current = row.values_at(*@cursor)
      return @incremental.validate!(current) if @incremental

      current.zip(@cursor_binds) { |value, bind| Database::Bind.new(type: bind.type, value: value) }
      order = @database.compare_cursor(current, @previous || current)
      raise Invalid if @previous && !order.positive?
      @previous = current
    rescue Database::Rejected
      raise InvalidCursor
    end
  end
end
