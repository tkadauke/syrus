module MysqlDbBrowser
  # Compiles a FilterBar FilterTree (the same and/or/not/chip JSON shape
  # FilterBar posts everywhere else in Syrus - see Filters::Ast) into a raw
  # SQL WHERE fragment. Resolve fields against the introspected schema, then
  # use the session to escape MySQL values or bind PostgreSQL parameters.
  class FilterTreeSqlCompiler
    class UnknownField < ArgumentError; end
    class UnsupportedOperator < ArgumentError; end

    DURATION_SECONDS = {
      "minutes" => 60,
      "hours" => 3_600,
      "days" => 86_400,
      "weeks" => 604_800,
      "months" => 2_592_000
    }.freeze

    def initialize(client:, filter_schema:, identifier_prefix: nil, dialect: Dialect::Mysql, resolve_column: nil)
      @context = dialect.filters(client)
      @resolve_column = resolve_column
      @fields = filter_schema.index_by { |field| field[:field].to_s }
      @identifier_prefix = identifier_prefix
    end

    # tree is the JSON-friendly Hash a FilterBar chip-bar submits (already
    # decoded from the `q` param via Filters::QueryParam.decode). Returns
    # nil when the tree has no chips, so callers can skip the WHERE clause
    # entirely instead of emitting a vacuous "WHERE 1=1".
    def compile(tree)
      ast = Syrus::Host::Filters::Ast.parse(tree)
      return nil if ast.is_a?(Syrus::Host::Filters::Ast::AndNode) && ast.children.empty?

      compile_node(ast)
    end

    private

    attr_reader :context, :fields

    def compile_node(node)
      case node
      when Syrus::Host::Filters::Ast::AndNode
        join(node.children, " AND ")
      when Syrus::Host::Filters::Ast::OrNode
        join(node.children, " OR ")
      when Syrus::Host::Filters::Ast::NotNode
        clause = compile_node(node.child)
        clause.present? ? "NOT (#{clause})" : nil
      when Syrus::Host::Filters::Ast::Chip
        compile_chip(node)
      else
        raise ArgumentError, "unknown filter node: #{node.class}"
      end
    end

    def join(children, glue)
      compiled = children.filter_map { |child| compile_node(child).presence }
      return nil if compiled.empty?

      compiled.map { |clause| "(#{clause})" }.join(glue)
    end

    def compile_chip(chip)
      field = fields[chip.field.to_s] or raise UnknownField, chip.field
      raise UnsupportedOperator, chip.op unless field[:operators].include?(chip.op.to_s)
      bucket = bucket_for(field[:bucket])
      return nil if bucket.value_required?(chip.op) && blank_filter_value?(chip.value)

      parts = @resolve_column ? @resolve_column.call(field[:field]) : [ field[:field] ]
      column = context.column([ @identifier_prefix.presence, *parts ].compact, field[:bucket])
      bucket.new(context: context, column: column).compile(chip.op, chip.value)
    end

    def bucket_for(name)
      FilterBucket.for_name(name)
    rescue FilterBucket::UnknownBucket => e
      raise UnsupportedOperator, e.message
    end

    def blank_filter_value?(value)
      case value
      when Array
        value.all? { |item| blank_filter_value?(item) }
      when Hash
        value.values.all? { |item| blank_filter_value?(item) }
      else
        value.blank?
      end
    end

    class CompilationContext
      def boolean(value) = value ? "1" : "0"
      def column(parts, _bucket) = parts.map { |part| SqlIdentifier.quote(part) }.join(".")

      def initialize(client)
        @client = client
      end

      def like(column, template, value)
        escaped = value.to_s.gsub(/[%_\\]/) { |char| "\\#{char}" }
        "#{column} LIKE #{quote(format(template, escaped))}"
      end

      def duration_ago(value)
        spec = value.is_a?(Hash) ? value : {}
        n = Integer(spec["n"] || spec[:n] || 0)
        unit = (spec["unit"] || spec[:unit]).to_s
        seconds = DURATION_SECONDS[unit] or raise ArgumentError, "unknown duration unit: #{unit.inspect}"
        Time.current - (seconds * n)
      end

      def quote_number(value)
        Float(value)
      rescue TypeError, ArgumentError
        "NULL"
      end

      def quote_time(value)
        time = value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone) ? value : Time.zone.parse(value.to_s)
        quote(time.strftime("%Y-%m-%d %H:%M:%S"))
      end

      def quote_list(value)
        Array(value).map { |item| quote(item) }.join(", ")
      end

      def quote(value)
        "'#{@client.escape(value.to_s)}'"
      end
    end
  end
end
