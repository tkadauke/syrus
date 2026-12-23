require "mcp"

module Mcp::Tools
  class SubmitVisualReviewTool < MCP::Tool
    VERDICTS = %w[needs_work approved skipped].freeze
    SKIP_REASONS = VisualReviewEvidenceGuard::SKIP_REASONS

    tool_name "submit_visual_review"

    description <<~DESC
      Stores visual review findings on the current Workflow.
      The visual_review step invokes an independent reviewer agent that
      drives a headless browser against its own preview; critique should
      capture concrete visual findings and verdict records whether the
      implementation needs more work, is approved, or was not visually
      testable (skipped).
    DESC

    input_schema(
      properties: {
        critique: {
          type: "string",
          description: "Concise Markdown critique with concrete visual findings, a short note that no blocking issues were found, or the reason visual review was skipped."
        },
        verdict: {
          type: "string",
          enum: VERDICTS,
          description: "needs_work when implementation changes are needed; approved when the change looks correct; skipped when the change isn't visually testable."
        },
        skip_reason: {
          type: "string",
          enum: SKIP_REASONS,
          description: "Required when verdict is skipped. environment_blocked when the preview, auth, credentials, seed data or tooling prevented review; not_ui_relevant when the change has no visual surface; other otherwise."
        }
      },
      required: %w[critique verdict]
    )

    class << self
      def call(critique:, verdict:, server_context:, skip_reason: nil)
        run = Mcp::Tools.run_from_context(server_context)
        context = McpToolContext.from_run(run)
        return Mcp::Tools.not_authorized unless McpToolPolicy.capability_permitted?(context, :submit_visual_review)

        normalized_critique = Mcp::Tools.utf8(critique).strip
        normalized_verdict = Mcp::Tools.utf8(verdict).strip

        return Mcp::Tools.invalid("critique is required") if normalized_critique.empty?
        return Mcp::Tools.invalid("verdict must be one of: #{VERDICTS.join(', ')}") unless VERDICTS.include?(normalized_verdict)

        normalized_skip_reason = Mcp::Tools.utf8(skip_reason).strip.presence
        if normalized_verdict == "skipped" && !SKIP_REASONS.include?(normalized_skip_reason)
          return Mcp::Tools.invalid("skip_reason is required when verdict is skipped and must be one of: #{SKIP_REASONS.join(', ')}")
        end
        normalized_skip_reason = nil unless normalized_verdict == "skipped"

        workflow = run.workflow
        iterations = Array(workflow.artifact("visual_review_iterations"))
        artifact_evidence = visual_artifacts_for_run(workflow, run)
        artifacts = artifact_evidence
        blocked_evidence_reason = VisualReviewEvidenceGuard.blocked_evidence_reason(
          job: run.job,
          artifacts: artifact_evidence,
          verdict: normalized_verdict,
          skip_reason: normalized_skip_reason,
          prompt: run.prompt
        )
        iteration = {
          "iteration" => run.step.iteration,
          "step_id" => run.step_id,
          "run_id" => run.id,
          "critique" => normalized_critique,
          "verdict" => normalized_verdict,
          "artifacts" => artifacts
        }
        iteration["skip_reason"] = normalized_skip_reason if normalized_skip_reason
        iteration["blocked_evidence_reason"] = blocked_evidence_reason if blocked_evidence_reason.present?
        iterations << iteration
        workflow.set_artifact!("visual_review_iterations", iterations)
        ReviewFindingEvents.record(
          workflow: workflow,
          step: run.step,
          run: run,
          review_kind: "visual",
          iteration: run.step.iteration,
          verdict: normalized_verdict,
          critique: normalized_critique,
          skipped: normalized_verdict == "skipped"
        )
        Mcp::Tools.write_log(run, "[mcp] submit_visual_review received: #{normalized_verdict}")

        MCP::Tool::Response.new([ { type: "text", text: response_message(normalized_verdict, artifact_evidence) } ])
      rescue StandardError => e
        Rails.logger.error("[Mcp::Tools::SubmitVisualReviewTool] #{e.class}: #{e.message}")
        MCP::Tool::Response.new([ { type: "text", text: "Error: #{e.class}: #{e.message}" } ], error: true)
      end

      def visual_artifacts_for_run(workflow, run)
        Array(workflow.artifact("typed_artifacts")).filter_map do |entry|
          next unless entry.is_a?(Hash)

          payload = entry["payload"]
          next unless payload.is_a?(Hash)
          next unless entry["run_id"].to_i == run.id
          next unless entry["renderer_type"] == "image_diff"
          next unless payload["content_type"].to_s.start_with?("image/")
          next if payload["image_url"].blank?

          {
            "type" => entry["type"],
            "title" => entry["title"],
            "image_url" => payload["image_url"],
            "content_type" => payload["content_type"],
            "byte_size" => payload["byte_size"],
            "page" => payload["page"],
            "viewport" => payload["viewport"],
            "source" => payload["source"],
            "captured_at" => payload["captured_at"],
            "provider_key" => payload["provider_key"],
            "target_name" => payload["target_name"],
            "screen_generation" => payload["screen_generation"],
            "checkpoint_label" => payload["checkpoint_label"],
            "created_at" => entry["created_at"]
          }.compact
        end
      end

      private

      def response_message(verdict, artifact_evidence)
        return "Saved." if verdict == "skipped" || artifact_evidence.any?

        "Saved. Warning: no image artifacts were submitted for this visual-review run. " \
          "Capture visual evidence first with submit_visual_artifact(capture_current_browser: true, ...), " \
          "or omit image inputs so submit_visual_artifact captures the current browser."
      end
    end
  end
end
