module DataInvariants
  # JSON values are kept verbatim for replay. Only the driver's bind values
  # are converted, in the order of the positional placeholders.
  class RuleDefinition
    class Invalid < Database::Rejected; end
    class InvalidCursor < Invalid; end

    DECODERS = {
      "decimal" => ->(value) { BigDecimal(value).tap { |n| raise Invalid unless n.finite? } },
      "date" => ->(value) { Date.iso8601(value) },
      "timestamp" => lambda do |value|
        raise Invalid unless value.match?(/(?:Z|[+-]\d\d:\d\d)\z/)
        Time.iso8601(value)
      end
    }.freeze

    attr_reader :evaluation, :binds, :sql, :keyset, :query_sql, :incremental

    def self.identity_keys(config)
      keys = config.fetch("identity_columns").dup
      keys << config["discriminator_column"] if config["discriminator_column"]
      keys
    end

    def self.cursor_uses_evidence?(config)
      config.dig("cursor", "columns")&.intersect?(config.fetch("evidence_columns"))
    end

    def self.published(version)
      draft(version.rule, **published_options(version))
    rescue Invalid
      raise
    rescue Database::Rejected, ArgumentError
      raise Invalid
    end

    def self.published_options(version)
      config = version.evaluation
      query = config.slice("adapter", "identity_columns", "discriminator_column", "parameters", "pagination", "cursor", "consistency")
      { sql: version.sql, settings: config.slice(*Rule::VERSION_SETTINGS), **query.symbolize_keys }
    end

    def self.draft(rule, settings: {}, **query)
      raise Invalid unless Hash === settings && settings.keys.map(&:to_s).uniq.size == settings.size
      settings.each do |key, value|
        raise Invalid unless Rule::VERSION_SETTINGS.include?(key.to_s)
        raise Invalid unless key.to_s == "evidence_columns" || Integer === value
      end

      rule.assign_attributes(settings.deep_dup)
      new(rule, **query)
    end

    def initialize(rule, adapter:, sql:, identity_columns:, discriminator_column: nil, parameters: [], pagination: nil,
      cursor: nil, consistency: "statement")
      raise Invalid unless String === sql && sql.bytesize <= 65_535
      @sql = sql.dup.freeze
      raise Invalid unless adapter == rule.target.adapter && %w[statement snapshot].include?(consistency)
      raise Invalid unless ColumnNames.valid?(identity_columns) && identity_columns.any?
      raise Invalid unless ColumnNames.valid?(rule.evidence_columns) && rule.evidence_columns.size <= 32
      columns = identity_columns.dup
      columns << discriminator_column unless discriminator_column.nil?
      raise Invalid unless ColumnNames.valid?(columns) && (columns & rule.evidence_columns).empty?
      raise Invalid unless [ rule.timeout_ms, rule.max_rows, rule.max_bytes ].all?(Integer)
      raise Invalid unless rule.timeout_ms.between?(1, 60_000) && rule.max_rows.between?(1, 10_000) &&
        rule.max_bytes.between?(1, 10.megabytes)

      @evaluation = {
        "target_id" => rule.target_id, "credential_id" => rule.target.read_credential_id, "adapter" => adapter,
        "identity_columns" => identity_columns, "discriminator_column" => discriminator_column,
        "policy" => rule.attributes.slice("severity", "interval_seconds").merge("job_policy" => rule.job_mode),
        "parameters" => parameters, "pagination" => pagination, "cursor" => cursor, "consistency" => consistency
      }.merge(rule.attributes.slice(*Rule::VERSION_SETTINGS)).deep_dup
      @evaluation["connection_id"] = rule.target.read_connection_id if rule.target.read_connection_id
      @binds = build_binds(@evaluation.fetch("parameters"))
      tokens = []
      Database::Statement.compile(@sql, binds, tokens: tokens) { "?" }
      raise Invalid if tokens.include?("offset") || tokens.each_cons(3).any? { |a, _, c| a == "limit" && c == "," }

      @unlimited = (tokens & %w[limit fetch]).empty?
      if Hash === cursor && cursor.key?("strategy")
        @incremental = Incremental.build(cursor, @sql)
        Keyset.validate_projection!(tokens, cursor.fetch("columns"))
      elsif !cursor.nil?
        validate_cursor(cursor)
      end
      raise InvalidCursor if self.class.cursor_uses_evidence?(@evaluation)

      @keyset = Keyset.new(@evaluation, tokens) unless pagination.nil?
      @query_sql = keyset ? keyset.sql(@sql) : @sql
    end

    def bound!(lower, upper)
      bounded, @interval_binds = incremental.bounded(lower, upper)
      @query_sql = keyset ? keyset.sql(bounded) : bounded
    end

    def unlimited? = @unlimited

    def page_size = keyset&.size || evaluation.fetch("max_rows")

    def query_binds(after: nil)
      binds + Array(@interval_binds) + (keyset ? keyset.binds(after) : [])
    end

    def cursor_binds
      @named.values_at(*evaluation.dig("cursor", "parameters"))
    end

    private

    def build_binds(parameters)
      raise Invalid unless Array === parameters && parameters.all? do |param|
        Hash === param && param.keys.to_set == %w[name type value].to_set
      end
      names = parameters.pluck("name")
      raise Invalid unless ColumnNames.valid?(names)

      binds = parameters.map do |param|
        type = param.fetch("type")
        value = param.fetch("value")
        raise Invalid unless String === type
        if !value.nil? && DECODERS.key?(type)
          raise Invalid unless String === value
          value = DECODERS.fetch(type).call(value)
        end
        Database::Bind.new(type: type.to_sym, value: value)
      end
      @named = names.zip(binds).to_h
      binds
    rescue ArgumentError, Database::Rejected
      raise Invalid, cause: nil
    end

    def validate_cursor(cursor)
      raise InvalidCursor unless Hash === cursor && cursor.keys.to_set == %w[columns parameters].to_set
      columns, names = cursor.values_at("columns", "parameters")
      raise InvalidCursor unless ColumnNames.valid?(columns) && columns.any? &&
        ColumnNames.valid?(names) && names.size == columns.size
      raise InvalidCursor unless names.all? { |name| %i[integer decimal date timestamp].include?(@named[name]&.type) }
      values = cursor_binds.map(&:value)
      raise InvalidCursor if values.any?(&:nil?) && !values.all?(&:nil?)
    end
  end
end
