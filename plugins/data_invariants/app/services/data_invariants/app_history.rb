module DataInvariants
  class AppHistory
    def initialize(access)
      @access = access
    end

    def version(record)
      draft = RuleDefinition.published_options(record).except(:adapter)
      # Keep 64-bit cursor settings exact in both the read-only view and the editor.
      if Hash === draft[:cursor]
        draft[:cursor] = draft[:cursor].transform_values do |value|
          Integer === value && value.abs >= 2**53 ? value.to_s : value
        end
      end
      config = draft.except(:sql)
      config[:parameters] = Array(config[:parameters]).map { |bind| bind.slice("name", "type") }
      result = { id: record.id, number: record.number, created_at: record.created_at, definition: config }
      if @access.actions.allowed?(:edit, target: record.rule.target)
        result[:draft] = draft
        # JavaScript numbers cannot round-trip every database integer.
        result[:draft][:parameters] = Array(result[:draft][:parameters]).map do |bind|
          bind["type"] == "integer" && Integer === bind["value"] ? bind.merge("value" => bind["value"].to_s) : bind
        end
        result[:editable] = config[:identity_columns].present? && record.rule.current_version == record &&
          @access.actions.allowed?(:test, target: record.rule.target)
      end
      result
    end

    def check(record)
      summary = ReadQueries.new(@access.views, check_id: record.id).read_data_invariant_check.fetch(:check)
      start = record.first_started_at || record.started_at
      usage = record.runtime_usage.to_h
      code = summary[:failure_code]
      summary.merge(
        version: record.rule_version.number, server_time: record.server_time,
        duration_ms: start && (((record.finished_at || Time.current) - start) * 1000).round,
        query_ms: usage["query_ms"], deferrals: usage.fetch("deferrals", 0),
        truncated: usage.fetch("truncated", false), failure: code && { code: code },
        lower: bound(record, record.cursor_lower), upper: bound(record, record.cursor_upper),
        can_view_violations: @access.views.accessible_rules("violations").exists?(id: record.rule_id),
        can_view_rule: @access.views.rules.exists?(id: record.rule_id)
      )
    end

    private

    def bound(record, values)
      return unless values
      return unless @access.actions.allowed?(:cursor, target: record.target)
      return unless Array === values && values.all? { |v| v.nil? || /\A[-+\d.:TZ ]+\z/.match?(v.to_s) }

      values.map(&:to_s)
    end
  end
end
