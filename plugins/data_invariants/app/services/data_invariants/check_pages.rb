module DataInvariants
  # The adapter drives this iterator inside one read-only repeatable-read
  # transaction. Only the seek key changes between statements.
  class CheckPages
    attr_reader :definition, :fingerprint, :complete, :budget

    def initialize(check, database)
      @check = check
      @budget = RuntimeBudget.new(check.target, check)
      version = check.rule_version
      config = version.evaluation
      @fingerprint = config.fetch("source_fingerprint")
      @types = config.fetch("identity_types")
      raise Database::Rejected unless config.fetch("credential_id") == check.target.read_credential_id &&
        config.fetch("target_id") == check.target_id && version.rule_id == check.rule_id

      @definition = RuleDefinition.published(version)
      @resolution = Resolution.new(check, definition, database)
      @incremental = definition.incremental unless check.reconciliation?
      @config = config
      @keyset = definition.keyset
      @checkpoint = check.page_checkpoint || {}
      @after = @checkpoint["key"]
      raise Database::Rejected if check.pages_completed.positive? && (!@keyset || !@after)

      @rows = check.rows_processed
      @bytes = check.bytes_processed
      @upper = check.cursor_upper
      @sample = RuleSample.new(definition, database, max_rows: config.fetch("max_rows") - @rows,
        max_bytes: config.fetch("max_bytes") - @bytes, previous_cursor: @upper, after: @after)
      return if @incremental || check.reconciliation?

      @cursor = config.dig("cursor", "columns")
      @lower = definition.cursor_binds.map { |bind| serialize(bind.value) } if @cursor
    end

    def guard_source(&guard)
      @source_current = guard
    end

    def observe!(row, &capture)
      time = Time.at(BigDecimal(row.fetch("epoch").to_s)).utc
      observations = { available: true }
      observations[:replica] = row["replica"] == "t" if row.key?("replica")
      if observations[:replica]
        replay = row["replay_epoch"].to_s
        if /\A\d{1,12}(?:\.\d{1,6})?\z/.match?(replay)
          observations[:replay_epoch] = replay
          observations[:lag_seconds] = [ time.to_f - replay.to_f, 0 ].max
        elsif Integer === row["lag"] && row["lag"] >= 0
          observations[:lag_seconds] = row["lag"]
        end
        position = row["position"].to_s
        observations[:position] = position if %r{\A(?:[0-9A-F]{1,8}/[0-9A-F]{1,8}|\d{1,20})\z}.match?(position)
      end
      limit = @check.target.limits["max_lag_seconds"]
      if limit && (!observations[:lag_seconds] || observations[:lag_seconds] > limit)
        persist!(observations: @check.observations.to_h.slice("cursor").merge(observations))
        raise RuntimeBudget::Pressure
      end
      if @incremental
        @lower = @check.cursor_lower
        time = @check.server_time || time
        observations[:cursor] = @check.observations.fetch("cursor")
        # Frozen bounds already passed validation at capture. A resumed
        # reset can legitimately precede the last completed check.
        unless @check.server_time
          @upper = @incremental.capture(time, &capture)
          validate_upper!(observations[:cursor])
        end
        definition.bound!(@lower, @upper)
      end
      persist!(server_time: time, observations: observations, cursor_lower: @lower, cursor_upper: @upper)
    end

    def finish! = @resolution.finish!

    def each
      @resolution.probe do |sql, binds|
        raise Database::Rejected unless @check.rule_version.pack_available?
        @probing = true
        yield binds, :targeted, sql
        @probing = false
      end
      page = @check.pages_completed
      loop do
        raise Database::Rejected unless DataInvariants.enabled? && @check.rule_version.pack_available? && @check.reload.running_attempt? && @check.rule.enabled?

        # The seek key covers the complete identity and increases strictly,
        # including across retries. Only retain fingerprints for this page.
        @violations = ViolationPage.new(@check, @config)
        @columns = false
        yield definition.query_binds(after: @after), page
        raise RuleSample::Invalid unless @columns

        page += 1
        checkpoint = @checkpoint.merge("key" => @after) if @keyset
        if @incremental
          checkpoint ||= {}
          checkpoint["fingerprints"] = @violations.fingerprints
        end
        persist!(pages_completed: page, cursor_upper: @upper, rows_processed: @rows,
          bytes_processed: @bytes, violation_count: @rows, page_checkpoint: checkpoint)
        break unless @sample.more
      end
      @complete = true
    end

    def columns!(fields, _pass)
      return @resolution.columns!(fields) if @probing

      @sample.columns!(fields)
      @columns = true
    end

    def add!(row)
      return @resolution.add!(row) if @probing

      bytes = @sample.add!(row)
      return unless bytes

      @bytes += bytes
      raise RuleSample::Invalid if @types && @types != @sample.types

      @after = @sample.last_key
      @violations.add!(row)
      @rows += 1
      @upper = row.values_at(*@cursor).map { |value| serialize(value) } if @cursor
    end

    private

    def validate_upper!(cursor)
      return if cursor.fetch("operation") == "full_reset" || !cursor["previous_check_id"]

      previous = Check.where(id: cursor["previous_check_id"]).pick(:cursor_upper)
      raise Database::Rejected if previous && (!@upper || (@upper <=> previous).negative?)
    end

    def serialize(value)
      Time === value ? value.getutc.iso8601(6) : value.as_json
    end

    def persist!(**attributes)
      Check.transaction(requires_new: true) do
        rule = Rule.lock.find(@check.rule_id)
        @check.lock!
        raise Database::Rejected unless @check.running_attempt? && DataInvariants.enabled? && @check.rule_version.pack_available? && rule.enabled?

        raise Database::Unavailable if @source_current && !@source_current.call

        @violations&.persist!
        budget.guard!(poll: false)
        attributes[:runtime_usage] = budget.usage.dup
        @check.update!(attributes)
      end
    end
  end
end
