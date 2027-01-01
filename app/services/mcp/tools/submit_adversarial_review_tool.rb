require "mcp"

module Mcp::Tools
  class SubmitAdversarialReviewTool < MCP::Tool
    VERDICTS = %w[needs_work approved declined].freeze

    tool_name "submit_adversarial_review"

    description <<~DESC
      Stores adversarial review findings on the current Workflow.
      The adversarial_review step invokes an independent reviewer agent;
      critique should capture concrete findings and verdict records whether
      the implementation needs more work or is approved.
    DESC

    input_schema(
      properties: {
        critique: {
          type: "string",
          description: "Concise Markdown critique with concrete findings, or a short note that no blocking issues were found."
        },
        verdict: {
          type: "string",
          enum: VERDICTS,
          description: "needs_work when implementation changes are needed; approved otherwise; declined when you cannot perform the review."
        }
      },
      required: %w[critique verdict]
    )

    class << self
      def call(critique:, verdict:, server_context:)
        run = Mcp::Tools.run_from_context(server_context)
        context = McpToolContext.from_run(run)
        return Mcp::Tools.not_authorized unless McpToolPolicy.capability_permitted?(context, :submit_adversarial_review)

        normalized_critique = Mcp::Tools.utf8(critique).strip
        normalized_verdict = Mcp::Tools.utf8(verdict).strip

        return Mcp::Tools.invalid("critique is required") if normalized_critique.empty?
        return Mcp::Tools.invalid("verdict must be one of: #{VERDICTS.join(', ')}") unless VERDICTS.include?(normalized_verdict)
        if normalized_verdict == ReviewDecline::VERDICT
          return ReviewDecline.record!(run, tool: "submit_adversarial_review", reason: normalized_critique)
        end

        ReviewEvidence::VerdictSubmission.call!(
          run: run,
          artifact_key: "adversarial_review_iterations",
          review_kind: "adversarial",
          verdict: normalized_verdict,
          critique: normalized_critique
        )
        Mcp::Tools.write_log(run, "[mcp] submit_adversarial_review received: #{normalized_verdict}")

        MCP::Tool::Response.new([ { type: "text", text: "Saved." } ])
      rescue Steps::AdversarialReview::MemoryPersistenceFailed
        raise
      rescue StandardError => e
        Rails.logger.error("[Mcp::Tools::SubmitAdversarialReviewTool] #{e.class}: #{e.message}")
        MCP::Tool::Response.new([ { type: "text", text: "Error: #{e.class}: #{e.message}" } ], error: true)
      end
    end
  end
end
