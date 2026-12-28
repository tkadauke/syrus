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

    attr_reader :evaluation, :binds, :sql

    def self.draft(rule, settings: {}, **query)
      raise Invalid unless Hash === settings && settings.keys.map(&:to_s).uniq.size == settings.size
      settings.each do |key, value|
        raise Invalid unless Rule::VERSION_SETTINGS.include?(key.to_s)
        raise Invalid unless key.to_s == "evidence_columns" || Integer === value
      end

      rule.assign_attributes(settings.deep_dup)
      new(rule, **query)
    end

    def initialize(rule, adapter:, sql:, identity_columns:, parameters: [], pagination: nil,
      cursor: nil, consistency: "statement")
      raise Invalid unless String === sql && sql.bytesize <= 65_535
      @sql = sql.dup.freeze
      raise Invalid unless adapter == rule.target.adapter && %w[statement snapshot].include?(consistency)
      raise Invalid unless ColumnNames.valid?(identity_columns) && identity_columns.any?
      raise Invalid unless ColumnNames.valid?(rule.evidence_columns) && rule.evidence_columns.size <= 32
      raise Invalid unless (identity_columns & rule.evidence_columns).empty?
      raise Invalid unless [ rule.timeout_ms, rule.max_rows, rule.max_bytes ].all?(Integer)
      raise Invalid unless rule.timeout_ms.between?(1, 60_000) && rule.max_rows.between?(1, 10_000) &&
        rule.max_bytes.between?(1, 10.megabytes)

      @evaluation = {
        "target_id" => rule.target_id, "credential_id" => rule.target.credential_id, "adapter" => adapter,
        "identity_columns" => identity_columns, "policy" => rule.attributes.slice("severity", "interval_seconds", "job_policy"),
        "parameters" => parameters, "pagination" => pagination, "cursor" => cursor, "consistency" => consistency
      }.merge(rule.attributes.slice(*Rule::VERSION_SETTINGS)).deep_dup
      @binds = build_binds(@evaluation.fetch("parameters"))
      validate_pagination(pagination, rule.max_rows) unless pagination.nil?
      validate_cursor(cursor, pagination) unless cursor.nil?
      Database::Statement.compile(@sql, binds) { "?" }
    end

    def page_size
      name = evaluation.dig("pagination", "limit")
      name ? @named.fetch(name).value : evaluation.fetch("max_rows")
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

    def validate_pagination(page, max_rows)
      raise Invalid unless Hash === page && page.keys.to_set == %w[limit offset].to_set
      limit, offset = @named.values_at(page["limit"], page["offset"])
      raise Invalid unless limit&.type == :integer && limit.value&.between?(1, max_rows) &&
        offset&.type == :integer && offset.value == 0
    end

    def validate_cursor(cursor, page)
      raise InvalidCursor unless Hash === cursor && cursor.keys.to_set == %w[columns parameters].to_set
      columns, names = cursor.values_at("columns", "parameters")
      raise InvalidCursor unless ColumnNames.valid?(columns) && columns.any? &&
        ColumnNames.valid?(names) && names.size == columns.size && (names & Array(page&.values)).empty?
      raise InvalidCursor unless names.all? { |name| %i[integer decimal date timestamp].include?(@named[name]&.type) }
      values = cursor_binds.map(&:value)
      raise InvalidCursor if values.any?(&:nil?) && !values.all?(&:nil?)
    end
  end
end
