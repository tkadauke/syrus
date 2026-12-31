module Admin
  class McpToolUsagePayload
    DEFAULT_WINDOW = 7.days
    MAX_WINDOW = 90.days
    DEFAULT_CARD_GAP_LIMIT = 20

    def initialize(params: {}, chat_session: nil, repository: nil, include_empty_filters: false)
      @params = params
      @chat_session = chat_session
      @repository = repository
      @include_empty_filters = include_empty_filters
    end

    def as_json
      usages = scoped_usages
      # Every breakdown below is rolled up from this one grouped read; see
      # Admin::McpToolUsageGroups for why they no longer query separately.
      groups = Admin::McpToolUsageGroups.load(usages)
      advertised = McpToolUsageRecorder.advertised_tools(
        surface: surface,
        chat_session: chat_session,
        repository: repository
      )
      totals = groups.totals
      used = used_tool_names(groups, totals)
      aggregated_tools = aggregated_tool_rows(groups)

      {
        window: {
          start: window_start.iso8601,
          end: window_end.iso8601
        },
        surface: surface.presence || "all",
        filters: filters_payload,
        totals: {
          calls: totals.fetch(:calls),
          errors: totals.fetch(:errors)
        },
        top_tools: tool_rows(aggregated_tools, order_by: :calls),
        error_rates: tool_rows(aggregated_tools, order_by: :error_rate),
        surface_breakdown: breakdown_rows(groups, :surface).sort_by { |row| row[:surface].to_s },
        provider_breakdown: breakdown_rows(groups, :provider).sort_by { |row| [ -row[:calls], row[:provider].to_s ] },
        server_breakdown: breakdown_rows(groups, :server_name).sort_by { |row| [ -row[:calls], row[:server_name].to_s ] },
        sidecar_mode_breakdown: breakdown_rows(groups, :sidecar_mode).sort_by { |row| row[:sidecar_mode].to_s },
        authority_breakdown: breakdown_rows(groups, :authority).sort_by { |row| row[:authority].to_s },
        unused_advertised_tools: (advertised - used).sort,
        custom_card_gaps: custom_card_gaps(groups),
        recent_calls: recent_call_rows(usages),
        startup_timing: startup_timing_payload
      }
    end

    private

    attr_reader :params

    def scoped_usages
      scope = McpToolUsage.in_window(window_start, window_end)
      scope = scope.where(surface: surface) if surface.present?
      scope = scope.where(normalized_tool_name: tool_name) if tool_name.present?
      scope = scope.where(server_name: server_name) if server_name.present?
      scope = scope.where(provider: provider) if provider.present?
      scope = scope.where(sidecar_mode: sidecar_mode) if sidecar_mode.present?
      scope = scope.where(daemon_worker_id: daemon_worker_id) if daemon_worker_id.present?
      scope = scope.where(authority: authority) if authority.present?
      scope = scope.where(status: status) if status.present?
      scope = scope.where(error: true) if error_param == "true"
      scope = scope.where(repository_id: integer_param(:repository_id)) if integer_param(:repository_id)
      scope = scope.where(user_id: integer_param(:user_id)) if integer_param(:user_id)
      scope = scope.where(job_id: integer_param(:job_id)) if integer_param(:job_id)
      scope = scope.where(workflow_id: integer_param(:workflow_id)) if integer_param(:workflow_id)
      scope = scope.where(run_id: integer_param(:run_id)) if integer_param(:run_id)
      scope = scope.where(chat_session_id: integer_param(:chat_session_id)) if integer_param(:chat_session_id)
      scope = scope.where("input_bytes >= ?", integer_param(:input_min)) if integer_param(:input_min)
      scope = scope.where("input_bytes <= ?", integer_param(:input_max)) if integer_param(:input_max)
      scope = scope.where("result_bytes >= ?", integer_param(:result_min)) if integer_param(:result_min)
      scope = scope.where("result_bytes <= ?", integer_param(:result_max)) if integer_param(:result_max)
      scope = scope.where(started_at: parse_time(params[:started_since])..) if parse_time(params[:started_since])
      scope = scope.where(completed_at: parse_time(params[:completed_since])..) if parse_time(params[:completed_since])
      scope
    end

    def filters_payload
      filters = {
        tool_name: tool_name,
        server_name: server_name,
        provider: provider,
        sidecar_mode: sidecar_mode,
        daemon_worker_id: daemon_worker_id,
        authority: authority,
        status: status,
        error: error_param,
        repository_id: integer_param(:repository_id),
        user_id: integer_param(:user_id),
        job_id: integer_param(:job_id),
        workflow_id: integer_param(:workflow_id),
        run_id: integer_param(:run_id),
        chat_session_id: integer_param(:chat_session_id)
      }
      return filters if include_empty_filters?

      filters.compact
    end

    def include_empty_filters?
      @include_empty_filters
    end

    def used_tool_names(groups, totals)
      return totals.fetch(:calls).positive? ? [ tool_name ] : [] if tool_name.present?

      groups.distinct(:normalized_tool_name)
    end

    def surface
      value = params[:surface].to_s
      return value if McpToolUsage::SURFACES.include?(value)

      nil
    end

    def tool_name
      @tool_name ||= normalized_filter_value(params[:tool_name] || params[:tool])
    end

    def server_name
      @server_name ||= normalized_filter_value(params[:server_name] || params[:server])
    end

    def provider
      @provider ||= normalized_filter_value(params[:provider])
    end

    def sidecar_mode
      value = normalized_filter_value(params[:sidecar_mode])
      McpToolUsage::SIDECAR_MODES.include?(value) ? value : nil
    end

    def daemon_worker_id
      @daemon_worker_id ||= normalized_filter_value(params[:daemon_worker_id])
    end

    def authority
      value = normalized_filter_value(params[:authority])
      McpToolUsage::AUTHORITIES.include?(value) ? value : nil
    end

    def status
      value = normalized_filter_value(params[:status])
      McpToolUsage::STATUSES.include?(value) ? value : nil
    end

    def error_param
      params[:error].to_s.presence
    end

    def integer_param(key)
      Integer(params[key], exception: false)
    end

    def normalized_filter_value(value)
      value.to_s.strip.presence
    end

    def window_start
      @window_start ||= begin
        explicit_start = parse_window_start(params[:start] || params[:since])
        start_time = explicit_start || (window_end - requested_window)
        [ start_time, window_end - MAX_WINDOW ].max
      end
    end

    def window_end
      @window_end ||= parse_time(params[:end] || params[:until]) || Time.current
    end

    def parse_time(value)
      return if value.blank?

      Time.zone.parse(value.to_s)
    rescue ArgumentError
      nil
    end

    def parse_window_start(value)
      return if value.blank?

      duration = parse_duration(value)
      return window_end - duration if duration

      parse_time(value)
    end

    def requested_window
      parse_duration(params[:window]) || parse_duration(params[:window_preset]) || DEFAULT_WINDOW
    end

    def parse_duration(value)
      return if value.blank?

      match = value.to_s.strip.downcase.match(/\A(\d+)\s*([hdw])\z/)
      return unless match

      amount = match[1].to_i
      return if amount <= 0

      duration = case match[2]
      when "h" then amount.hours
      when "d" then amount.days
      when "w" then amount.weeks
      end
      [ duration, MAX_WINDOW ].min
    end

    def aggregated_tool_rows(groups)
      groups.rollup(:normalized_tool_name, :server_name).map do |row|
        {
          tool_name: row[:normalized_tool_name],
          server_name: row[:server_name],
          calls: row[:calls],
          errors: row[:errors],
          error_rate: error_rate(row)
        }
      end
    end

    def tool_rows(rows, order_by:)
      rows.sort_by do |row|
        order_by == :error_rate ? [ -row[:error_rate], -row[:calls], row[:tool_name].to_s ] : [ -row[:calls], -row[:errors], row[:tool_name].to_s ]
      end.first(limit)
    end

    # One call/error row per value of `dimension`, keyed by that dimension.
    #
    # The sidecar mode breakdown puts stdio (transcript-derived) and
    # persistent (PersistentMcpDaemon dispatch boundary) call/error volumes
    # side by side, so tool consolidation work can tell whether the
    # persistent daemon path is actually taking traffic and whether it fails
    # more or less often than stdio. `sidecar_mode` is nil on rows recorded
    # before this column existed; those are grouped separately rather than
    # folded into "stdio" so historical gaps stay visible instead of silently
    # misattributed.
    def breakdown_rows(groups, dimension)
      groups.rollup(dimension).map do |row|
        {
          dimension => row[dimension],
          calls: row[:calls],
          errors: row[:errors],
          error_rate: error_rate(row)
        }
      end
    end

    def error_rate(row)
      row[:calls].positive? ? (row[:errors].to_f / row[:calls]).round(4) : 0.0
    end

    def custom_card_gaps(groups)
      advertised = McpToolUsageRecorder.advertised_tools(surface: "chat", chat_session: chat_session)
      Admin::McpToolCardCoverage.call(
        usage_groups: groups.select { |group| group.surface == "chat" },
        advertised_tools: advertised,
        single_tool_name: tool_name,
        chat_session: chat_session,
        workflow_transcript_logs: JobLog.all,
        workflow_advertised_tools: McpToolUsageRecorder.advertised_tools(surface: "workflow")
      )
    end

    def limit
      value = params[:limit].to_i
      return 20 if value <= 0

      [ value, 100 ].min
    end

    # Individual call rows for operators tracing a specific failure or
    # deciding whether a tool is actually reached from the surfaces it
    # claims to serve. Never includes raw tool input/result -- only the
    # bounded, already-truncated `error_message_summary` McpToolUsageRecorder
    # stores -- and links back to the originating Job/Workflow/Run/chat
    # instead of duplicating their data.
    def recent_call_rows(usages)
      usages.includes(:job, :run, :chat_session, workflow: :job)
            .order(created_at: :desc)
            .limit(recent_limit)
            .map { |usage| recent_call_row(usage) }
    end

    def recent_call_row(usage)
      {
        id: usage.id,
        occurred_at: (usage.completed_at || usage.started_at || usage.created_at).iso8601,
        surface: usage.surface,
        provider: usage.provider,
        tool_name: usage.tool_name,
        server_name: usage.server_name,
        status: usage.status,
        error: usage.error,
        error_class: usage.error_class,
        error_message_summary: usage.error_message_summary,
        sidecar_mode: usage.sidecar_mode,
        daemon_worker_id: usage.daemon_worker_id,
        authority: usage.authority,
        job_id: usage.job_id,
        job_path: usage.job_id ? "/jobs/#{usage.job_id}" : nil,
        workflow_id: usage.workflow_id,
        workflow_path: usage.workflow ? App::WorkflowNavigation.path(usage.workflow) : nil,
        run_id: usage.run_id,
        run_path: usage.run_id ? "/admin/runs/#{usage.run_id}/transcript" : nil,
        chat_session_id: usage.chat_session_id,
        chat_path: usage.chat_session_id ? "/chats/#{usage.chat_session_id}" : nil,
        repository_id: usage.repository_id,
        user_id: usage.user_id,
        input_bytes: usage.input_bytes,
        result_bytes: usage.result_bytes,
        started_at: usage.started_at&.iso8601,
        completed_at: usage.completed_at&.iso8601
      }
    end

    def recent_limit
      value = params[:recent_limit].to_i
      return 25 if value <= 0

      [ value, 100 ].min
    end

    # Separate data model (McpStartupPhaseEvent, not McpToolUsage) rendered
    # on the same admin page rather than a new one -- see
    # Admin::McpStartupTimingPayload. Reuses this request's own window/
    # provider/server params so one filter bar controls both sections.
    def startup_timing_payload
      Admin::McpStartupTimingPayload.new(params: params).as_json
    end

    attr_reader :chat_session, :repository
  end
end
