require "mcp"

module Monitors
  module McpTools
    # How an investigation reports: a typed verdict, the evidence it relied on
    # and exactly one proposed fix. It records what it is given; it never makes
    # the fix.
    class SubmitMonitorInvestigationTool < MCP::Tool
      extend ToolSupport

      tool_name "submit_monitor_investigation"

      description <<~DESC
        Report the result of this monitor investigation. verdict is the cause: #{Verdict.names.join(', ')}.
        evidence lists the step results and artifacts of the failing run you relied on, by id. proposal is exactly one
        proposed fix for the operator to accept or reject: a fix_job (title and description), a monitor_change
        (definition and/or settings, with a reason) or a rollback of one deploy of the target (deploy_event_id and a
        reason). An inconclusive verdict takes no proposal. You never make the fix yourself.
      DESC

      input_schema(
        properties: {
          verdict: { type: "string", enum: Verdict.names, description: "The cause of the failure." },
          summary: { type: "string", description: "What you found, in a few paragraphs of markdown." },
          evidence: {
            type: "array",
            description: "Step results and artifacts of the failing run that support the verdict.",
            items: {
              type: "object",
              properties: { type: { type: "string", enum: Investigations::Report::EVIDENCE_TYPES }, id: { type: "integer" } },
              required: %w[type id]
            }
          },
          proposal: {
            type: "object",
            description: "Exactly one proposed fix; omit it for an inconclusive verdict.",
            properties: {
              kind: { type: "string", enum: Investigations::Proposals.kinds },
              title: { type: "string", description: "fix_job: the Job title." },
              description: { type: "string", description: "fix_job: what to change and how to verify it." },
              definition: { type: "object", description: "monitor_change: the new definition." },
              settings: { type: "object", description: "monitor_change: the changed settings." },
              deploy_event_id: { type: "integer", description: "rollback: the deploy to roll back." },
              reason: { type: "string", description: "monitor_change and rollback: why." }
            },
            required: %w[kind]
          }
        },
        required: %w[verdict summary evidence]
      )

      class << self
        def call(verdict:, summary:, server_context:, evidence: nil, proposal: nil)
          guarded(server_context) do
            job = Syrus::Host::ToolContext.from_server_context(server_context).job
            result = Investigations::Report.new(job_id: job.id).call(verdict: verdict, summary: summary, evidence: evidence, proposal: proposal)
            next refusal_response(result.refusals) unless result.ok?

            investigation = result.value
            answer(
              investigation_id: investigation.id, incident_id: investigation.incident_id, verdict: investigation.verdict,
              proposal_state: investigation.proposal_state, escalated: investigation.escalated?
            )
          end
        end
      end
    end
  end
end
