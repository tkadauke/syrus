module DataInvariants
  # The adapter drives this iterator inside one read-only repeatable-read
  # transaction. Page offsets change, the initial cursor predicate stays fixed.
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
      @sample = RuleSample.new(definition, database, max_rows: config.fetch("max_rows"))
      @offset = config.fetch("parameters").pluck("name").index(config.dig("pagination", "offset"))
      @cursor = config.dig("cursor", "columns")
      @lower = definition.cursor_binds.map { |bind| serialize(bind.value) } if @cursor
      @rows = @bytes = @page_start = 0
    end

    def observe!(row)
      time = Time.at(BigDecimal(row.fetch("epoch").to_s)).utc
      observations = { available: true }
      observations[:replica] = row["replica"] == "t" if row.key?("replica")
      observations[:replay_epoch] = row["replay_epoch"] if row["replay_epoch"]
      persist!(server_time: time, observations: observations, cursor_lower: @lower)
    end

    def each
      page = 0
      loop do
        raise Database::Rejected unless DataInvariants.enabled? && @check.reload.state == "running" && @check.rule.enabled?

        @page_start = @rows
        @columns = false
        binds = definition.binds.dup
        binds[@offset] = Database::Bind.new(type: :integer, value: @page_start) if @offset
        yield binds, page
        raise RuleSample::Invalid unless @columns

        page += 1
        persist!(pages_completed: page, cursor_upper: @upper, rows_processed: @rows,
          bytes_processed: @bytes, violation_count: @rows)
        break unless @offset && @rows - @page_start == definition.page_size
      end
    end

    def columns!(fields, _pass)
      @sample.columns!(fields)
      @columns = true
    end

    def add!(row)
      raise RuleSample::Truncated if @rows - @page_start >= definition.page_size

      @bytes += @sample.add!(row)
      raise RuleSample::Invalid if @types && @types != @sample.types

      @rows += 1
      @upper = row.values_at(*@cursor).map { |value| serialize(value) } if @cursor
    end

    private

    def serialize(value)
      Time === value ? value.getutc.iso8601(6) : value.as_json
    end

    def persist!(**attributes)
      @check.with_lock do
        raise Database::Rejected unless @check.state == "running"

        @check.update!(attributes)
      end
    end
  end
end
