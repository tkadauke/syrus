require "mcp"

module Monitors
  module McpTools
    class SubmitMonitorInvestigationTool < MCP::Tool
      extend InvestigationToolSupport

      tool_name "submit_monitor_investigation"

      description <<~DESC
        Report the result of a monitor investigation, once, in the investigate step and before submit_report. Give a
        typed verdict (product_regression, environment, provider_outage, monitor_defect or inconclusive), the evidence
        you relied on as references to step results and artifacts from the input, and exactly one proposed fix: a
        fix_job with a drafted title and description, a monitor_change (a definition and/or settings), or a rollback
        of a deploy named by its deploy_event_id. You never make the fix: the operator accepts or rejects it.
        An inconclusive verdict goes to the operator, and the investigation is never retried.
      DESC

      input_schema(
        properties: {
          verdict: { type: "string", enum: Investigation::VERDICTS, description: "The cause of the failure." },
          summary: { type: "string", description: "Why you reached the verdict, in a few sentences." },
          evidence: {
            type: "array",
            description: "References to the step results and artifacts the verdict rests on.",
            items: {
              type: "object",
              properties: {
                kind: { type: "string", enum: Investigations::Submission::EVIDENCE_KINDS },
                id: { type: "integer" }
              },
              required: %w[kind id]
            }
          },
          proposal: {
            type: "object",
            description: "Exactly one proposed fix.",
            properties: {
              kind: { type: "string", enum: Investigations::Submission::PROPOSAL_KINDS },
              title: { type: "string", description: "fix_job: the Job title." },
              description: { type: "string", description: "fix_job: the drafted Job description." },
              definition: { type: "object", description: "monitor_change: the complete new monitor definition." },
              settings: { type: "object", description: "monitor_change: settings to change (interval_minutes, after_deploy, alert_policy, notification_channels, product_regression_handling)." },
              deploy_event_id: { type: "integer", description: "rollback: the deploy to roll back, from the revisions section." },
              reason: { type: "string", description: "Why this fix." }
            },
            required: %w[kind]
          }
        },
        required: %w[verdict]
      )

      class << self
        def call(verdict:, server_context:, summary: nil, evidence: nil, proposal: nil)
          job = Syrus::Host::ToolContext.from_server_context(server_context).job
          return refusal_response([ Refusal.new(:investigation_unknown) ]) unless job

          result = Investigations::Submission.new.call(job_id: job.id, verdict: verdict, summary: summary, evidence: evidence, proposal: proposal)
          return refusal_response(result.refusals) unless result.ok?

          investigation = result.value
          Syrus::Host::McpTools.success(
            failure_id: investigation.failure_id, investigation_id: investigation.id, verdict: investigation.verdict, proposal_kind: investigation.proposal_kind,
            decision: investigation.decision, escalated: investigation.escalated?
          )
        end
      end
    end
  end
end
