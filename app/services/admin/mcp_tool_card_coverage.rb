module Admin
  class McpToolCardCoverage
    Card = Data.define(:tool_name, :owner_type, :owner_name, :has_collapsed_summary, :path) do
      def strong? = has_collapsed_summary
    end

    Owner = Data.define(:tool_name, :owner_type, :owner_name) do
      def recommendation_target
        owner_type == "plugin" ? "plugin:#{owner_name}" : "core"
      end
    end

    CORE_CARD_GLOB = "app/frontend/routes/chat/tool_cards/*.tsx"
    PLUGIN_CARD_GLOB = "plugins/*/app/frontend/tool_cards/*.tsx"
    TEST_CARD_PATTERN = /\.test\.tsx\z/
    TOOL_NAME_PATTERN = /toolName:\s*["']([^"']+)["']/
    TOOL_CARD_FACTORY_PATTERN = /export\s+default\s+\w+\(["']([^"']+)["'](?:\s*,[^)]*)?\)/
    TOOL_CARD_BOUND_FACTORY_PATTERN = /(?:const|let|var)\s+(\w+)\s*=\s*\w+\(["']([^"']+)["'](?:\s*,[^)]*)?\)[\s\S]*?export\s+default\s+\1\b/
    TOOL_CARD_SPREAD_FACTORY_PATTERN = /(?:const|let|var)\s+(\w+)(?:\s*:\s*[^=]+)?\s*=\s*\w+\(["']([^"']+)["'](?:\s*,[^)]*)?\)[\s\S]*?export\s+default\s*\{[\s\S]*?\.\.\.\1\b/
    EXPLICIT_CARD_STATUSES = {
      "refresh_push_credentials" => "generic",
      "hold_job_relaunches" => "generic",
      "eject_train_member" => "generic",
      "rebuild_merge_train" => "generic",
      "file_data_invariant_job" => "generic",
      "create_data_invariant_rule" => "generic",
      "update_data_invariant_rule" => "generic",
      "enable_data_invariant_rule" => "generic",
      "disable_data_invariant_rule" => "generic",
      "test_data_invariant_rule" => "generic",
      "run_data_invariant_rule" => "generic",
      "reset_data_invariant_cursor" => "generic",
      "list_data_invariant_rules" => "generic",
      "list_data_invariant_connections" => "generic",
      "bind_data_invariant_connection" => "generic",
      "read_data_invariant_rule" => "generic",
      "list_data_invariant_checks" => "generic",
      "read_data_invariant_check" => "generic",
      "list_data_invariant_violations" => "generic",
      "read_data_invariant_violation" => "generic",
      "list_data_invariant_job_links" => "generic",
      "dismiss_chat_event" => "hidden",
      "start_loop" => "generic",
      "pause_loop" => "generic",
      "resume_loop" => "generic",
      "stop_loop" => "generic",
      "list_loops" => "generic",
      "list_pending_actions" => "generic",
      "list_open_agent_questions" => "generic",
      "answer_agent_question" => "generic",
      "withdraw_pending_action" => "generic",
      "list_permissions" => "generic",
      "explain_permission" => "generic",
      "grant_permission" => "generic",
      "deny_permission" => "generic",
      "revoke_permission" => "generic",
      "create_permission_lease" => "generic",
      "revoke_permission_lease" => "generic",
      "apply_permission_preset" => "generic",
      "cancel_authorization_request" => "generic",
      "discover_coworker_capabilities" => "generic",
      "request_permission" => "generic",
      "surrender_permission_lease" => "generic",
      "request_permission_revocation" => "generic",
      "inspect_workflow_outcome_overrides" => "generic",
      "request_workflow_outcome_override" => "generic",
      "read_provider_routing_rules" => "generic",
      "explain_provider_routing" => "generic",
      "mutate_provider_routing_rules" => "generic",
      "inspect_preview_versions" => "generic",
      "reset_workspace" => "hidden",
      "override_job_planned_execution" => "generic",
      "read_backend_exception_events" => "generic",
      "read_browser_error_events" => "generic",
      "read_performance_log_events" => "generic",
      "read_performance_diagnostics" => "generic",
      "read_metrics_diagnostics" => "generic",
      "read_worker_occupancy" => "generic",
      "read_workflow_timeline" => "generic",
      "read_workflow_waterfall" => "generic",
      "read_admission_diagnostics" => "generic",
      "diagnose_run_queue" => "generic",
      "read_syrus_logs" => "generic",
      "read_repository_file" => "generic",
      "unland_job" => "generic",
      "unland_epic" => "generic",
      "close_job" => "generic",
      "detach_job" => "generic",
      "runtime_wait" => "generic",
      "mail_search" => "generic",
      "mail_read_message" => "generic",
      "personal_calendar_list_events" => "generic",
      "personal_calendar_get_event" => "generic"
    }.freeze

    class << self
      def call(usages:, advertised_tools:, single_tool_name: nil, chat_session: nil, workflow_transcript_logs: nil, workflow_advertised_tools: nil)
        new(usages: usages, advertised_tools: advertised_tools, single_tool_name: single_tool_name, chat_session: chat_session,
            workflow_transcript_logs: workflow_transcript_logs, workflow_advertised_tools: workflow_advertised_tools).as_json
      end
    end

    def initialize(usages:, advertised_tools:, single_tool_name: nil, chat_session: nil, workflow_transcript_logs: nil, workflow_advertised_tools: nil)
      @workflow_transcript_logs = workflow_transcript_logs
      @workflow_advertised_tools = workflow_advertised_tools&.map(&:to_s)&.uniq&.sort
      @usages = usages
      @advertised_tools = advertised_tools.map(&:to_s).uniq.sort
      @single_tool_name = single_tool_name.to_s.presence
      @chat_session = chat_session
    end

    def as_json
      payload = base_json
      payload[:workflow_transcript_tools] = workflow_transcript_tool_rows if @workflow_transcript_logs || @workflow_advertised_tools
      payload
    end

    def base_json
      {
        ranked_gaps: ranked_gap_rows,
        high_volume_without_custom_card: missing_card_rows(used_tool_rows),
        high_error_with_weak_or_no_custom_card: weak_or_missing_card_rows(error_tool_rows),
        unused_advertised_tools: unused_advertised_tool_rows,
        unclassified_advertised_tools: unclassified_advertised_tool_rows
      }
    end

    # Workflow run transcript rows (JobLog kind tool_call/tool_result) carry
    # tool names in provider-native or sidecar-namespaced forms. Classify each
    # canonical tool as registered / weak / generic / hidden / deferred /
    # missing, and count rows whose structured metadata is too incomplete to
    # pair into a card (metadata_unrenderable) so they are not silently
    # excluded from gap analysis.
    WORKFLOW_SIDECAR_PREFIX = "syrus-mcp-sidecar."
    WORKFLOW_TRANSCRIPT_ROW_LIMIT = 5_000

    def self.canonical_tool_name(name)
      name = name.to_s
      if name.start_with?("mcp__")
        parts = name.split("__")
        return parts.length >= 3 ? parts.drop(2).join("__") : name
      end
      name.delete_prefix(WORKFLOW_SIDECAR_PREFIX).delete_prefix("syrus-chat-sidecar.").delete_prefix("syrus-chat-deferred-sidecar.")
    end

    private

    attr_reader :usages, :advertised_tools, :single_tool_name, :chat_session

    def workflow_transcript_tool_rows
      by_tool = Hash.new { |h, k| h[k] = { calls: 0, results: 0, unrenderable: 0 } }
      unrenderable_total = 0
      # Workflow-advertised tools are included even before they show up in a
      # transcript, so unused tools without a card are not silently excluded.
      Array(@workflow_advertised_tools).each { |name| by_tool[name] }

      (@workflow_transcript_logs || JobLog.none).where(kind: %w[tool_call tool_result]).order(id: :desc)
        .limit(WORKFLOW_TRANSCRIPT_ROW_LIMIT).pluck(:kind, :tool_metadata).each do |kind, metadata|
        metadata = {} unless metadata.is_a?(Hash)
        name = metadata["tool_name"].to_s
        use_id = metadata["tool_use_id"].to_s
        # A call needs a name; a result needs the id that pairs it with a call.
        broken = kind == "tool_call" ? name.blank? : use_id.blank?
        unrenderable_total += 1 if broken
        # Claude tool_result rows carry only the pairing id; they render with
        # their call, so there is no per-tool bucket for them.
        next if name.blank?
        entry = by_tool[self.class.canonical_tool_name(name)]
        kind == "tool_call" ? entry[:calls] += 1 : entry[:results] += 1
        entry[:unrenderable] += 1 if broken
      end

      rows = by_tool.map do |tool_name, counts|
        owner = owners[tool_name]
        counts.merge(
          tool_name: tool_name,
          advertised: Array(@workflow_advertised_tools).include?(tool_name),
          card_status: counts[:unrenderable].positive? ? "metadata_unrenderable" : card_status_for(tool_name),
          owner_type: owner&.owner_type,
          owner_name: owner&.owner_name
        )
      end
      rows << { tool_name: nil, calls: 0, results: 0, unrenderable: unrenderable_total, card_status: "metadata_unrenderable" } if unrenderable_total.positive? && rows.none? { |r| r[:unrenderable].positive? }
      rows.sort_by { |row| [ -(row[:calls] + row[:results]), row[:tool_name].to_s ] }
    end

    def used_tool_rows
      @used_tool_rows ||= used_rank_rows.map do |row|
        row.slice(:tool_name, :calls, :errors, :error_rate)
      end
    end

    def error_tool_rows
      @error_tool_rows ||= if single_tool_name
        used_tool_rows.select { |row| row[:errors].positive? }
      else
        aggregate_rows(usages, order_by: :error_rate)
      end
    end

    def aggregate_rows(scope, order_by:)
      grouped = scope
        .group(:normalized_tool_name)
        .then { |relation| order_by == :error_rate ? relation.having(Arel.sql("#{error_count_expression} > 0")) : relation }
        .order(aggregate_order(order_by))
        .limit(Admin::McpToolUsagePayload::DEFAULT_CARD_GAP_LIMIT)
        .pluck(:normalized_tool_name, Arel.sql(count_expression), Arel.sql(error_count_expression))

      grouped.map do |tool_name, count, errors|
        count = count.to_i
        errors = errors.to_i
        {
          tool_name: tool_name.to_s,
          calls: count,
          errors: errors,
          error_rate: count.positive? ? (errors.to_f / count).round(4) : 0.0
        }
      end
    end

    def ranked_gap_rows
      rows = used_rank_rows.filter_map do |row|
        card = cards[row[:tool_name]]
        next if card&.strong?

        ranked_row_payload(row, card: card)
      end

      used = rows.map { |row| row[:tool_name] }.to_set
      unused_advertised_tool_rows.each do |row|
        next if row[:card_status] == "registered"
        next if used.include?(row[:tool_name])

        rows << row.merge(
          calls: 0,
          errors: 0,
          error_rate: 0.0,
          result_bytes: 0,
          last_used_at: nil,
          server_names: [],
          recommendation: "ignore_for_now"
        )
      end

      rows
        .sort_by { |row| ranked_sort_key(row) }
        .first(Admin::McpToolUsagePayload::DEFAULT_CARD_GAP_LIMIT)
    end

    def used_rank_rows
      @used_rank_rows ||= begin
        grouped = gap_candidate_usages
          .group(:normalized_tool_name)
          .order(Arel.sql("#{count_expression} DESC, #{error_count_expression} DESC, #{result_bytes_expression} DESC, #{last_used_expression} DESC, #{McpToolUsage.quoted_table_name}.normalized_tool_name ASC"))
          .limit(Admin::McpToolUsagePayload::DEFAULT_CARD_GAP_LIMIT)
          .pluck(
            :normalized_tool_name,
            Arel.sql(count_expression),
            Arel.sql(error_count_expression),
            Arel.sql(result_bytes_expression),
            Arel.sql(last_used_expression),
            Arel.sql(server_names_expression)
          )

        grouped.map do |tool_name, count, errors, result_bytes, last_used_at, server_names|
          count = count.to_i
          errors = errors.to_i
          {
            tool_name: tool_name.to_s,
            calls: count,
            errors: errors,
            error_rate: count.positive? ? (errors.to_f / count).round(4) : 0.0,
            result_bytes: result_bytes.to_i,
            last_used_at: last_used_at,
            server_names: server_names.to_s.split(",").reject(&:blank?).sort
          }
        end
      end
    end

    def gap_candidate_usages
      return usages if strong_card_tool_names.empty?

      usages.where.not(normalized_tool_name: strong_card_tool_names)
    end

    def aggregate_order(order_by)
      if order_by == :error_rate
        Arel.sql("#{error_rate_expression} DESC, #{error_count_expression} DESC, #{McpToolUsage.quoted_table_name}.normalized_tool_name ASC")
      else
        Arel.sql("#{count_expression} DESC, #{McpToolUsage.quoted_table_name}.normalized_tool_name ASC")
      end
    end

    def count_expression
      "COUNT(*)"
    end

    def error_count_expression
      "SUM(CASE WHEN #{McpToolUsage.quoted_table_name}.error THEN 1 ELSE 0 END)"
    end

    def error_rate_expression
      "(#{error_count_expression} * 1.0 / NULLIF(#{count_expression}, 0))"
    end

    def result_bytes_expression
      "COALESCE(SUM(#{McpToolUsage.quoted_table_name}.result_bytes), 0)"
    end

    def last_used_expression
      "MAX(COALESCE(#{McpToolUsage.quoted_table_name}.completed_at, #{McpToolUsage.quoted_table_name}.started_at, #{McpToolUsage.quoted_table_name}.created_at))"
    end

    def server_names_expression
      "GROUP_CONCAT(DISTINCT #{McpToolUsage.quoted_table_name}.server_name)"
    end

    def missing_card_rows(rows)
      rows.filter_map do |row|
        next if cards.key?(row[:tool_name]) || explicit_card_status(row[:tool_name])

        row_payload(row).merge(card_status: card_status_for(row[:tool_name]))
      end
    end

    def weak_or_missing_card_rows(rows)
      rows.filter_map do |row|
        card = cards[row[:tool_name]]
        next if card&.strong? || explicit_card_status(row[:tool_name]) == "hidden"

        row_payload(row).merge(card_status: card_status_for(row[:tool_name], card: card))
      end
    end

    def unused_advertised_tool_rows
      @unused_advertised_tool_rows ||= begin
        used = usages.distinct.pluck(:normalized_tool_name).map(&:to_s).to_set
        (advertised_tools - used.to_a).map do |tool_name|
          owner = owners[tool_name] || Owner.new(tool_name: tool_name, owner_type: "core", owner_name: "core")
          card = cards[tool_name]
          {
            tool_name: tool_name,
            owner_type: owner.owner_type,
            owner_name: owner.owner_name,
            recommendation_target: owner.recommendation_target,
            card_status: card_status_for(tool_name, card: card)
          }
        end
      end
    end

    def unclassified_advertised_tool_rows
      @unclassified_advertised_tool_rows ||= advertised_tools.filter_map do |tool_name|
        next if cards.key?(tool_name) || explicit_card_status(tool_name)

        owner = owners[tool_name] || Owner.new(tool_name: tool_name, owner_type: "core", owner_name: "core")
        {
          tool_name: tool_name,
          owner_type: owner.owner_type,
          owner_name: owner.owner_name,
          recommendation_target: owner.recommendation_target,
          card_status: "missing"
        }
      end
    end

    def row_payload(row)
      owner = owners[row[:tool_name]] || Owner.new(tool_name: row[:tool_name], owner_type: "core", owner_name: "core")
      {
        tool_name: row[:tool_name],
        calls: row[:calls],
        errors: row[:errors],
        error_rate: row[:error_rate],
        owner_type: owner.owner_type,
        owner_name: owner.owner_name,
        recommendation_target: owner.recommendation_target
      }
    end

    def ranked_row_payload(row, card:)
      row_payload(row).merge(
        card_status: card_status_for(row[:tool_name], card: card),
        result_bytes: row[:result_bytes],
        last_used_at: iso8601_time(row[:last_used_at]),
        server_names: row[:server_names],
        recommendation: recommendation_for(row)
      )
    end

    def recommendation_for(row)
      return "custom_card_next" if row[:calls] >= 10 || row[:errors].positive? || row[:result_bytes] >= 64.kilobytes
      return "watch" if row[:calls].positive?

      "ignore_for_now"
    end

    def ranked_sort_key(row)
      [
        -row[:calls].to_i,
        -row[:errors].to_i,
        -row[:result_bytes].to_i,
        row[:last_used_at].present? ? -utc_time(row[:last_used_at]).to_i : 0,
        row[:tool_name].to_s
      ]
    end

    def iso8601_time(value)
      return if value.blank?

      utc_time(value)&.iso8601
    rescue ArgumentError, TypeError
      nil
    end

    def utc_time(value)
      return value.utc if value.respond_to?(:utc)

      Time.find_zone!("UTC").parse(value.to_s)
    end

    def owners
      @owners ||= core_tool_owners.merge(plugin_tool_owners)
    end

    def strong_card_tool_names
      @strong_card_tool_names ||= cards.values.select(&:strong?).map(&:tool_name)
    end

    def explicit_card_status(tool_name)
      EXPLICIT_CARD_STATUSES[tool_name.to_s]
    end

    def card_status_for(tool_name, card: cards[tool_name])
      return "registered" if card&.strong?
      return "weak" if card

      explicit_card_status(tool_name) || "missing"
    end

    def core_tool_owners
      McpToolRegistry.summaries(surface: :chat).each_with_object({}) do |entry, index|
        tool_name = entry[:tool_name].to_s
        index[tool_name] = Owner.new(tool_name: tool_name, owner_type: "core", owner_name: "core")
      end
    end

    def plugin_tool_owners
      enabled_tool_sets = Syrus::Plugin::Toolkit.chat_tool_sets.to_set
      Syrus::PluginRegistry.all_plugins.each_with_object({}) do |manifest, index|
        Array(Syrus::Plugin::Toolkit.chat_tool_set_for(manifest)).select { |tool_set| enabled_tool_sets.include?(tool_set) }.each do |tool_set|
          plugin_tool_names(tool_set).each do |tool_name|
            index[tool_name] = Owner.new(tool_name: tool_name, owner_type: "plugin", owner_name: manifest.name)
          end
        end
      end
    end

    def plugin_tool_names(tool_set)
      McpToolUsageRecorder::CHAT_TOOL_TIERS.flat_map do |tier|
        next [] unless plugin_chat_tool_set_available?(tool_set, tier: tier)

        tool_definitions(tool_set, tier: tier)
      end.filter_map { |definition| definition[:name].presence&.to_s }.uniq
    end

    def plugin_chat_tool_set_available?(tool_set, tier:)
      tool_set.available_for?(chat_session, tier: tier)
    rescue StandardError, NoMethodError
      false
    end

    def tool_definitions(tool_set, tier:)
      method = tool_set.method(:tool_definitions)
      keywords = method.parameters.select { |type, _name| type == :key || type == :keyreq }.map(&:last)
      if keywords.include?(:tier)
        args = { tier: tier }
        args[:chat_session] = chat_session if keywords.include?(:chat_session)
        return Array(tool_set.tool_definitions(**args))
      end
      return Array(tool_set.tool_definitions(context: nil)) if keywords.include?(:context)

      Array(tool_set.tool_definitions)
    rescue StandardError, NotImplementedError
      []
    end

    def cards
      @cards ||= card_paths.each_with_object({}) do |path, index|
        card = card_from_path(path)
        index[card.tool_name] = card if card
      end
    end

    def card_paths
      (Dir.glob(Rails.root.join(CORE_CARD_GLOB).to_s) + Dir.glob(Rails.root.join(PLUGIN_CARD_GLOB).to_s))
        .reject { |path| path.match?(TEST_CARD_PATTERN) }
    end

    def card_from_path(path)
      source = File.read(path)
      tool_name = source[TOOL_NAME_PATTERN, 1] || source[TOOL_CARD_FACTORY_PATTERN, 1] || source[TOOL_CARD_BOUND_FACTORY_PATTERN, 2] || source[TOOL_CARD_SPREAD_FACTORY_PATTERN, 2]
      return if tool_name.blank?

      owner_type, owner_name = card_owner(path)
      Card.new(
        tool_name: tool_name,
        owner_type: owner_type,
        owner_name: owner_name,
        has_collapsed_summary: source.include?("collapsedSummary") || source.match?(TOOL_CARD_FACTORY_PATTERN) || source.match?(TOOL_CARD_BOUND_FACTORY_PATTERN) || source.match?(TOOL_CARD_SPREAD_FACTORY_PATTERN),
        path: relative_path(path)
      )
    rescue Errno::ENOENT
      nil
    end

    def card_owner(path)
      relative = relative_path(path)
      match = relative.match(%r{\Aplugins/([^/]+)/})
      return [ "plugin", match[1] ] if match

      [ "core", "core" ]
    end

    def relative_path(path)
      Pathname.new(path).relative_path_from(Rails.root).to_s
    rescue ArgumentError
      path.to_s
    end
  end
end
