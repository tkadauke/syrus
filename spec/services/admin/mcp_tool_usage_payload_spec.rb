require "rails_helper"

RSpec.describe Admin::McpToolUsagePayload do
  let(:now) { Time.zone.parse("2026-09-10 19:15:00") }

  let(:breakdowns) do
    %i[top_tools error_rates surface_breakdown provider_breakdown server_breakdown sidecar_mode_breakdown authority_breakdown]
  end

  # MySQL answers every aggregate over a window of mcp_tool_usages with a
  # scan of the whole table, so the page's cost is the number of times it
  # reads that table, not the number of rows it returns.
  def usage_table_reads
    statements = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      next if payload[:name] == "SCHEMA" || payload[:cached]

      statements << payload[:sql].to_s if payload[:sql].to_s.match?(/\bFROM\s+["`]?mcp_tool_usages\b/i)
    end
    payload = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { described_class.new.as_json }
    [ payload, statements ]
  end

  def create_usages(values_per_dimension:)
    combinations = McpToolUsage::SURFACES.first(values_per_dimension)
      .product(
        %w[claude codex muse].first(values_per_dimension),
        McpToolUsage::SIDECAR_MODES.first(values_per_dimension),
        McpToolUsage::AUTHORITIES.first(values_per_dimension),
        %w[chat-sidecar workflow-sidecar other-sidecar].first(values_per_dimension)
      )
    combinations.each_with_index do |(surface, provider, sidecar_mode, authority, server_name), index|
      tool_name = "tool_#{index % (values_per_dimension * 2)}"
      McpToolUsage.create!(
        surface:, provider:, sidecar_mode:, authority:, server_name:,
        raw_tool_name: "#{server_name}.#{tool_name}", tool_name:, normalized_tool_name: tool_name,
        status: index.odd? ? "failed" : "completed", error: index.odd?, result_bytes: index * 100,
        created_at: (index + 1).minutes.ago, updated_at: (index + 1).minutes.ago
      )
    end
  end

  it "reads mcp_tool_usages a fixed number of times however many breakdowns and values it reports" do
    travel_to(now) do
      create_usages(values_per_dimension: 1)
      _narrow_payload, narrow_reads = usage_table_reads
      McpToolUsage.delete_all

      create_usages(values_per_dimension: 3)
      payload, reads = usage_table_reads

      expect(breakdowns.map { |key| [ key, payload.fetch(key).size ] }).to all(satisfy { |(_key, size)| size > 1 })
      expect(payload.dig(:custom_card_gaps, :ranked_gaps)).not_to be_empty
      expect(reads.size).to eq(narrow_reads.size),
        "more distinct tools, servers, surfaces or providers made the payload read mcp_tool_usages more often:\n#{reads.join("\n")}"
      # One grouped read for every breakdown and the custom-card gaps, one for
      # the recent-calls page, and one read of headroom. Reading once per
      # breakdown took 12 reads, each a full-table scan in production.
      expect(reads.size).to be <= 3,
        "the payload read mcp_tool_usages #{reads.size} times; derive new breakdowns from Admin::McpToolUsageGroups:\n#{reads.join("\n")}"
    end
  end

  it "rolls every breakdown up to the window's totals" do
    travel_to(now) do
      create_usages(values_per_dimension: 3)

      payload = described_class.new.as_json
      totals = payload.fetch(:totals)

      (breakdowns - %i[top_tools error_rates]).each do |key|
        rows = payload.fetch(key)
        expect([ rows.sum { |row| row[:calls] }, rows.sum { |row| row[:errors] } ]).to eq(totals.values_at(:calls, :errors)), "#{key} does not add up to the totals"
      end
      expect(payload.fetch(:surface_breakdown)).to contain_exactly(
        include(surface: "chat", calls: McpToolUsage.where(surface: "chat").count, errors: McpToolUsage.where(surface: "chat", error: true).count),
        include(surface: "workflow", calls: McpToolUsage.where(surface: "workflow").count, errors: McpToolUsage.where(surface: "workflow", error: true).count)
      )
    end
  end
end
