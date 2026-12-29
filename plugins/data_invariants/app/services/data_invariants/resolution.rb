module DataInvariants
  # Negative evidence lives only for this attempt. Apply it under the same
  # locks and in the same transaction as successful check completion.
  class Resolution
    BATCH_SIZE = 100

    def initialize(check, definition, database)
      @check = check
      @definition = definition
      @config = check.rule_version.evaluation
      @open = Violation.unresolved.where(rule_id: check.rule_id, target_id: check.target_id,
        identity_generation: @config.fetch("identity_generation"))
      @database = database
      @full = definition.unlimited? && (check.reconciliation? || !@config["cursor"])
      @resumed = check.pages_completed.positive?
    end

    def probe
      return unless @definition.incremental && @definition.unlimited? && !@full

      # Confirmed rows move to the back of the queue. Bound the extra read
      # independently so a backlog cannot consume the candidate scan budget.
      batch = @open.order(:last_detected_at, :id).limit([ BATCH_SIZE, @config.fetch("max_rows") ].min).to_a
      return if batch.empty?

      @expected = batch.index_by(&:fingerprint)
      @matches = ViolationPage.new(@check, @config)
      @sample = RuleSample.new(@definition, @database, targeted: true, max_rows: batch.size)
      keys = RuleDefinition.identity_keys(@config)
      predicate = keys.map { |key| "known_rows.#{key} = ?" }.join(" AND ")
      conditions = Array.new(batch.size, "(#{predicate})").join(" OR ")
      sql = "SELECT * FROM (#{@definition.sql}) AS known_rows WHERE #{conditions} LIMIT ?"
      binds = batch.flat_map do |episode|
        identity = JSON.parse(episode.identity_values)
        keys.map do |key|
          value = identity.fetch(key)
          Database::Bind.new(type: Integer === value ? :integer : :text, value: value)
        end
      end
      yield sql, @definition.binds + binds + [ Database::Bind.new(type: :integer, value: batch.size + 1) ]
      raise RuleSample::Invalid unless @sample.columns_checked? && (@matches.fingerprints - @expected.keys).empty?
    end

    def columns!(fields) = @sample.columns!(fields)

    def add!(row)
      @sample.add!(row)
      @matches.add!(row)
    end

    def finish!
      if @matches
        missing = @expected.except(*@matches.fingerprints).values
        @matches.exclude!(@check.occurrences.where(fingerprint: @matches.fingerprints).pluck(:fingerprint))
        @matches.persist!
        # A fresh confirmation deserves an occurrence on this check, even
        # when an earlier page already counted it before an explicit resume.
        carried = @check.page_checkpoint.fetch("candidate_check_ids", [])
        overlap = Occurrence.where(check_id: carried, fingerprint: @matches.fingerprints).distinct.count(:fingerprint)
        @check.violation_count += @matches.fingerprints.size - overlap
        resolve(@open.where(id: missing.map(&:id)), "targeted")
      elsif @full && !@resumed
        resolve(@open, "complete")
      end
    end

    private

    def resolve(scope, reason)
      # A newer detection (including one from a concurrent version) wins.
      absent = scope.where(last_detected_at: ...@check.started_at)
        .where.not(id: @check.occurrences.select(:violation_id))
      now = Time.current
      absent.update_all(open_slot: nil, resolved_at: now, updated_at: now,
        resolution_check_id: @check.id, resolution_reason: "#{reason} check #{@check.id}")
    end
  end
end
