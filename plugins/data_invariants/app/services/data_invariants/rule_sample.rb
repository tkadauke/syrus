module DataInvariants
  class RuleSample
    class Invalid < Database::Rejected; end

    def self.verify!(definition, database)
      passes = Array.new(2) { new(definition, database) }
      source = database.verify(definition.sql, binds: definition.binds, timeout_ms: definition.evaluation.fetch("timeout_ms"),
        on_columns: ->(fields, pass) { passes.fetch(pass).columns!(fields) }) do |row, pass|
        passes.fetch(pass).add!(row)
      end
      raise Invalid unless passes.all?(&:columns_checked?) && passes.first.identities == passes.last.identities
      raise Invalid unless Database::Source === source

      [ passes.first.types, source ]
    end

    attr_reader :identities, :types

    def initialize(definition, database)
      config = definition.evaluation
      @database = database
      @identity = config.fetch("identity_columns")
      @cursor = config.dig("cursor", "columns") || []
      @columns = @identity | config.fetch("evidence_columns") | @cursor
      @max_rows = definition.page_size
      @remaining = config.fetch("max_bytes")
      @identities = Set.new
      if config["cursor"]
        @cursor_binds = definition.cursor_binds
        @previous = @cursor_binds.map(&:value)
        @previous = nil if @previous.all?(&:nil?)
      end
    end

    def columns!(fields)
      raise Invalid unless fields.sort == @columns.sort
      @checked = true
    end

    def columns_checked? = @checked

    def add!(row)
      raise Invalid unless columns_checked? && identities.size < @max_rows && row.keys.sort == @columns.sort
      @remaining -= row.to_json.bytesize
      raise Invalid if @remaining.negative?

      key = row.values_at(*@identity)
      raise Invalid unless key.all? { |value| Integer === value || (String === value && value.present?) }
      row_types = key.map { |value| value.class.name }
      @types ||= row_types
      raise Invalid unless row_types == types && identities.add?(key)
      return if @cursor.empty?

      current = row.values_at(*@cursor)
      current.zip(@cursor_binds) { |value, bind| Database::Bind.new(type: bind.type, value: value) }
      order = @database.compare_cursor(current, @previous || current)
      raise Invalid if @previous && !order.positive?
      @previous = current
    end
  end
end
