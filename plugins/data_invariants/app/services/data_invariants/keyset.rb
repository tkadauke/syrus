module DataInvariants
  # Only direct integer identities have both portable ordering and a lossless
  # JSON/driver round trip. The complete identity breaks ties in every prefix.
  class Keyset
    attr_reader :size

    def initialize(config, tokens)
      page = config.fetch("pagination")
      raise RuleDefinition::Invalid unless Hash === page && page.keys.to_set == %w[columns page_size].to_set

      @columns = page["columns"]
      @size = page["page_size"]
      raise RuleDefinition::Invalid unless Integer === size && size.between?(1, config.fetch("max_rows"))
      raise RuleDefinition::Invalid unless ColumnNames.valid?(@columns) &&
        @columns.sort == RuleDefinition.identity_keys(config).sort && @columns.map(&:downcase).uniq.size == @columns.size
      self.class.validate_projection!(tokens, @columns)
      @nulls = config.fetch("adapter") == "postgresql" ? " NULLS FIRST" : ""
    end

    def self.validate_projection!(tokens, columns)
      raise RuleDefinition::Invalid unless tokens.first == "select" && tokens.count("select") == 1 &&
        (tokens & %w[order limit union intersect except over]).empty?

      # Split only at projection boundaries. Quoted literals and function
      # arguments cannot supply a direct column declaration.
      projections = []
      depth = 0
      term = []
      tokens.drop(1).each do |token|
        break if depth.zero? && token == "from"

        if depth.zero? && token == ","
          projections << term.join(" ")
          term = []
          next
        end
        depth += 1 if token == "("
        depth -= 1 if token == ")"
        term << token
      end
      projections << term.join(" ")
      direct = projections.filter_map do |term|
        match = term.match(/\A(?:\w+ \. )?([a-z_]\w*)(?: as ([a-z_]\w*))?\z/)
        next unless match && !%w[current_timestamp current_date current_time localtimestamp].include?(match[1])

        match[2] || match[1]
      end
      raise RuleDefinition::Invalid unless (columns.map(&:downcase) - direct).empty?
    end

    def sql(base)
      keys = @columns.map { |name| "page_rows.#{name}" }
      order = keys.map { |key| "#{key} ASC#{@nulls}" }.join(", ")
      placeholders = Array.new(keys.size, "?").join(", ")
      "SELECT * FROM (#{base}) AS page_rows WHERE ? = 1 OR (#{keys.join(', ')}) > (#{placeholders}) " \
        "ORDER BY #{order} LIMIT ?"
    end

    def binds(after)
      validate!(after) if after
      values = [ after ? 0 : 1, *(after || Array.new(@columns.size)), size + 1 ]
      values.map { |value| Database::Bind.new(type: :integer, value: value) }
    end

    def advance(row, previous)
      key = row.values_at(*@columns)
      validate!(key)
      raise RuleSample::Invalid if previous && (key <=> previous) != 1

      key
    end

    private

    def validate!(key)
      raise RuleSample::Invalid unless Array === key && key.size == @columns.size &&
        key.all? { |value| Integer === value && value.between?(-(2**63), 2**63 - 1) }
    end
  end
end
