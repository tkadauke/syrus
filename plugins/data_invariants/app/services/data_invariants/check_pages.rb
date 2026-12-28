module DataInvariants
  # The adapter drives this iterator inside one read-only repeatable-read
  # transaction. Only the seek key changes between statements.
  class CheckPages
    attr_reader :definition, :fingerprint

    def initialize(check, database)
      @check = check
      version = check.rule_version
      config = version.evaluation
      @fingerprint = config.fetch("source_fingerprint")
      @types = config.fetch("identity_types")
      raise Database::Rejected unless config.fetch("credential_id") == check.target.credential_id &&
        config.fetch("target_id") == check.target_id && version.rule_id == check.rule_id

      query = config.slice("adapter", "identity_columns", "parameters", "pagination", "cursor", "consistency")
      @definition = RuleDefinition.draft(check.rule, sql: version.sql,
        settings: config.slice(*Rule::VERSION_SETTINGS), **query.symbolize_keys)
      @keyset = definition.keyset
      @checkpoint = check.page_checkpoint || {}
      @after = @checkpoint["key"]
      raise Database::Rejected if check.pages_completed.positive? && (!@keyset || !@after)

      @rows = check.rows_processed
      @bytes = check.bytes_processed
      @upper = check.cursor_upper
      @sample = RuleSample.new(definition, database, max_rows: config.fetch("max_rows") - @rows,
        max_bytes: config.fetch("max_bytes") - @bytes, previous_cursor: @upper, after: @after)
      @cursor = config.dig("cursor", "columns")
      @lower = definition.cursor_binds.map { |bind| serialize(bind.value) } if @cursor
    end

    def observe!(row)
      time = Time.at(BigDecimal(row.fetch("epoch").to_s)).utc
      observations = { available: true }
      observations[:replica] = row["replica"] == "t" if row.key?("replica")
      observations[:replay_epoch] = row["replay_epoch"] if row["replay_epoch"]
      persist!(server_time: time, observations: observations, cursor_lower: @lower)
    end

    def each
      page = @check.pages_completed
      loop do
        raise Database::Rejected unless DataInvariants.enabled? && @check.reload.running_attempt? && @check.rule.enabled?

        @page_start = @rows
        @columns = @more = false
        yield definition.query_binds(after: @after, lookahead: true), page
        raise RuleSample::Invalid unless @columns

        page += 1
        checkpoint = @checkpoint.merge("key" => @after) if @keyset
        persist!(pages_completed: page, cursor_upper: @upper, rows_processed: @rows,
          bytes_processed: @bytes, violation_count: @rows, page_checkpoint: checkpoint)
        break unless @more
      end
    end

    def columns!(fields, _pass)
      @sample.columns!(fields)
      @columns = true
    end

    def add!(row)
      # Inspect one extra key before committing. A duplicate straddling the
      # boundary would otherwise disappear behind the strict seek predicate.
      if @rows - @page_start >= definition.page_size
        raise RuleSample::Truncated unless @keyset && !@more

        @keyset.advance(row, @after)
        @more = true
        return
      end

      @bytes += @sample.add!(row)
      raise RuleSample::Invalid if @types && @types != @sample.types

      @after = @sample.last_key
      @rows += 1
      @upper = row.values_at(*@cursor).map { |value| serialize(value) } if @cursor
    end

    private

    def serialize(value)
      Time === value ? value.getutc.iso8601(6) : value.as_json
    end

    def persist!(**attributes)
      @check.with_lock do
        raise Database::Rejected unless @check.running_attempt? && DataInvariants.enabled? && @check.rule.enabled?

        @check.update!(attributes)
      end
    end
  end
end
