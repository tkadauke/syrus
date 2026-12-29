module DataInvariants
  # Called under the rule lock. One outstanding interval per version makes
  # the latest completed Check the durable cursor, including across retries.
  class CursorPlan
    class Invalid < StandardError; end

    def initialize(version, operation, from, pending: nil)
      @pending = pending
      raise Invalid if pending && (operation || from)
      @version = version
      @cursor = version.evaluation["cursor"]
      @operation = operation.nil? ? "resume" : operation
      @from = from
      @checks = Check.where(rule_id: version.rule_id, rule_version_id: version.id).where.not(trigger_kind: "reconciliation").lock
    end

    def attributes
      # The worker rejects overlapping definitions before scanning. Don't copy
      # raw bounds from older checks while scheduling that rejection.
      return {} if RuleDefinition.cursor_uses_evidence?(@version.evaluation)

      return pending_attributes if @pending

      latest = @checks.where(state: "completed").select(:id, :cursor_upper).last
      @origin = latest
      @provenance = { "strategy" => @cursor.fetch("strategy"), "operation" => @operation,
        "overlap" => @cursor.fetch("overlap", 0), "previous_check_id" => latest&.id }
      actions = { "resume" => method(:resume), "rewind" => method(:rewind), "full_reset" => method(:reset) }
      attrs = actions.fetch(@operation) { raise Invalid }.call
      attrs.merge(observations: { "cursor" => @provenance })
    end

    private

    def pending_attributes
      prior = Check.where(rule_id: @version.rule_id, state: "completed").find(@pending["from_check_id"]) if @pending["from_check_id"]
      @provenance = @pending.merge("strategy" => @cursor.fetch("strategy"), "overlap" => @cursor.fetch("overlap", 0))
      start_at(prior).merge(observations: { "cursor" => @provenance })
    end

    def resume
      return start_at(@origin) if @from.nil?

      prior = @checks.where(state: %w[failed unavailable]).find_by(id: @from)
      raise Invalid unless prior&.server_time && prior.observations.dig("cursor", "previous_check_id") == @origin&.id
      raise Invalid unless prior.page_checkpoint&.dig("key") && @version.evaluation["consistency"] == "statement"

      @provenance["from_check_id"] = prior.id
      attrs = prior.attributes.slice("cursor_lower", "cursor_upper", "server_time", "rows_processed", "bytes_processed",
        "violation_count", "pages_completed", "page_checkpoint").symbolize_keys
      # Keep only contributors to the carried row count. Repeated interruptions
      # before the next page commits must not grow the checkpoint.
      if prior.occurrences.exists?
        contributors = prior.page_checkpoint.fetch("candidate_check_ids", [])
        attrs[:page_checkpoint] = prior.page_checkpoint.merge("candidate_check_ids" => contributors + [ prior.id ])
      end
      attrs
    end

    def rewind
      prior = @checks.where(state: "completed").find_by(id: @from)
      raise Invalid unless prior

      start_at(prior)
    end

    def reset
      raise Invalid if @from

      start_at(nil)
    end

    def start_at(prior)
      @provenance["from_check_id"] = prior&.id
      strategy = Incremental.build(@cursor, @version.sql)
      { cursor_lower: strategy.lower(prior&.cursor_upper) }
    end
  end
end
