module Monitors
  module McpTools
    # What the two investigation tools share: the agent's Job identifies the
    # investigation, so a tool can only ever touch the investigation its own Job
    # was started for.
    module InvestigationToolSupport
      private

      def investigation_of(server_context)
        job = Syrus::Host::ToolContext.from_server_context(server_context).job
        job && Investigation.find_by(job_id: job.id)
      end

      def refusal_response(refusals)
        refusals = Array(refusals)
        issues = refusals.map { |refusal| refusal.to_h.merge(message: refusal.message) }
        body = { error: { code: refusals.first.code.to_s, message: refusals.first.message, issues: issues } }
        MCP::Tool::Response.new([ { type: "text", text: JSON.generate(body) } ], error: true)
      end
    end
  end
end
