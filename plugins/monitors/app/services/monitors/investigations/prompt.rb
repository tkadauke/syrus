module Monitors
  module Investigations
    # The Job description of an investigation: what to do, how to report, and
    # the whole failing run as data. It is instruction for an agent, not copy
    # for a person, so it is English.
    class Prompt
      def initialize(incident, input: Input.new(incident).call)
        @incident = incident
        @input = input
      end

      def to_s
        <<~PROMPT
          Investigate a confirmed failure of the monitor "#{incident.monitor.name}": step "#{incident.step_id}" failed with outcome "#{incident.outcome_code}" and the repeats confirmed it.

          Find the cause from the evidence below. Do not change the repository, the monitor or the deployment: this investigation only reports, and an operator accepts or rejects what you propose.

          Report through the `submit_monitor_investigation` tool, never in prose, in this investigate step and before the final report:
          - `verdict`: one of #{Verdict.names.join(', ')}. Use `inconclusive` when the evidence does not settle the cause; it needs no proposal.
          - `evidence`: the step results and artifacts you relied on, as `{ "type": "step_result" | "artifact", "id": <id> }` references into the failing run below.
          - `proposal`: for every other verdict, exactly one proposed fix, of kind #{Proposals.kinds.join(', ')}. A fix Job needs `title` and `description` (what to change and how to verify it); a monitor change needs `definition` and/or `settings` and a `reason`; a rollback needs the `deploy_event_id` of one of the deploys listed under `revisions` and a `reason`.

          `monitor_show` and `monitor_runs` read the same records if you need more than is given here. The input below has secrets redacted.

          ```json
          #{JSON.pretty_generate(@input)}
          ```
        PROMPT
      end

      private

      attr_reader :incident
    end
  end
end
