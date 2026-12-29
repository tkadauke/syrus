module DataInvariants
  # Tests use a fresh copy of the rule. No publication or evaluation state
  # enters the report, including the SQL, binds, plan text and cursor values.
  class RuleTest
    MAX_ROWS = 100
    MAX_BYTES = 65_536
    TIMEOUT_MS = 5_000
    SAMPLE_SIZE = 5

    def self.call(rule:, context:, cancelled: -> { false }, saved_version: nil, **draft)
      new(cancelled).call(rule, context, draft, saved_version:)
    end

    # Keep source identity internal. The operator report remains redacted.
    attr_reader :source, :types

    def initialize(cancelled)
      @cancelled = cancelled
      @stop = Object.new
      @sample_key = SecureRandom.random_bytes(32)
      @report = {
        classification: :unchecked, schema: :unchecked, output: :unchecked, stable_order: :unchecked,
        cursor: :unchecked, explain: nil, rows: 0, bytes: 0, truncated: false, samples: [], warnings: []
      }
    end

    def call(rule, context, draft, saved_version: nil)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @report[:status] = catch(@stop) do
        check_cancelled!
        copy = rule.new_record? ? rule.dup : Rule.find(rule.id)
        stop!(:invalid_definition) unless copy.target
        # Validate the same target snapshot the adapter will use, after reloading the rule.
        if saved_version && Target::EXTERNAL_ADAPTERS.include?(copy.target.adapter)
          binding = saved_version.evaluation.values_at("target_id", "credential_id", "connection_id")
          raise ActiveRecord::RecordNotFound if copy.connection_changed? || !copy.target.read_connection_id ||
            binding != [ copy.target_id, copy.target.read_credential_id, copy.target.read_connection_id ]
        end
        @definition = RuleDefinition.draft(copy, **draft)
        @config = @definition.evaluation
        @report[:classification] = :read_only_select
        @report[:cursor] = :not_configured unless @config["cursor"]
        check_order_clause
        unless Database.adapter_for(copy.target).supported?(copy.target)
          warn_once(:use_mysql_or_postgresql)
          stop!(:unsupported_adapter)
        end
        verify(copy.target.database(context: context))
      end
      @report
    rescue RuleDefinition::InvalidCursor
      @report.merge!(status: :invalid_definition, cursor: :invalid)
    rescue RuleDefinition::Invalid, ArgumentError
      @report.merge!(status: :invalid_definition)
    rescue RuntimeBudget::Exhausted
      @report.merge!(status: :truncated, truncated: true)
    rescue Database::Rejected
      if @definition
        @report.merge!(status: :rejected)
      else
        @report.merge!(status: :rejected, classification: :rejected)
      end
    rescue Database::InvalidSql
      @report.merge!(status: :invalid_sql, classification: :invalid)
    rescue Database::InvalidSchema
      @report.merge!(status: :invalid_schema, schema: :invalid)
    rescue Database::Unsupported
      warn_once(:check_adapter_version_and_query_features)
      @report.merge!(status: :unsupported_feature)
    rescue Database::Interrupted
      @report.merge!(status: :interrupted)
    rescue Database::Unavailable
      @report.merge!(status: :unavailable)
    ensure
      if @plan&.any?
        @report[:explain] = @plan.summary
        @report[:warnings] |= @plan.warnings
      end
      @report[:duration_ms] = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
    end

    private

    def stop!(status) = throw(@stop, status)

    def check_cancelled!
      stop!(:cancelled) if @cancelled.call
    end

    def warn_once(code)
      @report[:warnings] |= [ code ]
    end

    def verify(database)
      @passes = Array.new(2) do
        RuleSample.new(@definition, database, max_rows: [ @definition.page_size, MAX_ROWS ].min,
          max_bytes: [ @config.fetch("max_bytes"), MAX_BYTES ].min)
      end
      @sequences = [ [], [] ]
      @plan = ExplainSummary.new
      source = database.preview(@definition.query_sql, binds: @definition.query_binds,
        timeout_ms: [ @config.fetch("timeout_ms"), TIMEOUT_MS ].min,
        before_dispatch: method(:check_cancelled!), on_plan: method(:plan!), on_columns: method(:columns!)) do |row, pass|
        check_cancelled!
        observe!(row, pass)
      end
      check_cancelled!
      stop!(:unavailable) unless Database::Source === source && @passes.all?(&:columns_checked?)
      first, second = @sequences
      @report[:output] = :valid
      @report[:cursor] = first.empty? ? :unobserved : :valid if @config["cursor"]
      if first != second
        @report[:stable_order] = :unstable
        warn_once(:order_by_unique_key)
        return :unstable_order
      end
      @source = source
      @types = @passes.first.types
      @report[:stable_order] = :observed if first.any? && @ordered
      :ok
    end

    def plan!(row)
      check_cancelled!
      return if @plan.add(row)

      warn_once(:simplify_query_plan)
      @report[:truncated] = true
      stop!(:truncated)
    end

    def columns!(fields, pass)
      check_cancelled!
      warn_once(:check_adapter_explain_support) unless @plan.any?
      @passes.fetch(pass).columns!(fields)
      @report[:schema] = :valid
    rescue RuleSample::Invalid
      @report[:schema] = :invalid
      stop!(:invalid_schema)
    end

    def observe!(row, pass)
      bytes = @passes.fetch(pass).add!(row)
      return unless bytes
      key = row.values_at(*RuleDefinition.identity_keys(@config))
      @sequences.fetch(pass) << key
      return unless pass.zero?

      @report[:rows] += 1
      @report[:bytes] += bytes
      return if @report[:samples].size >= SAMPLE_SIZE

      @report[:samples] << {
        identity: OpenSSL::HMAC.hexdigest("SHA256", @sample_key, key.to_json),
        evidence: @config.fetch("evidence_columns").map { |name| row.fetch(name).nil? ? nil : "[redacted]" }
      }
    rescue RuleSample::Truncated
      @report[:truncated] = true
      stop!(:truncated)
    rescue RuleSample::InvalidCursor
      @report[:cursor] = :invalid
      warn_once(:use_strictly_ascending_cursor)
      stop!(:invalid_cursor)
    rescue RuleSample::Invalid
      @report[:output] = :invalid
      stop!(:invalid_output)
    end

    # Only simple outer ORDER BY columns establish a deterministic key.
    # Inner sorts, window functions and quoted literals cannot satisfy it.
    def check_order_clause
      return @ordered = true if @definition.keyset

      tokens = []
      Database::Statement.compile(@definition.sql, @definition.binds, top_level: tokens) { "?" }
      index = tokens.rindex("order")
      keys = @config.dig("cursor", "columns") || RuleDefinition.identity_keys(@config)
      order = index && tokens[index + 1] == "by" ? tokens.drop(index + 2) : []
      terms = order.take_while { |token| !%w[limit offset].include?(token) }.join(" ").split(/ *, */)
      columns = terms.map { |term| term[/\A(?:\w+ \. )?(\w+)(?: asc)?\z/, 1] }
      @ordered = columns.first(keys.size) == keys.map(&:downcase)
      return if @ordered

      @report[:stable_order] = :unverified
      warn_once(:order_by_unique_key)
    end
  end
end
