module OperatorBriefing
  module StepToolPolicy
    class Base
      POLICIES = {
        "briefing_generate_run" => GenerateRun,
        "briefing_dive_investigate" => DiveInvestigate,
        "submit_dive_report" => SubmitDiveReport
      }.freeze

      def self.for(step_kind)
        POLICIES.fetch(step_kind.to_s, None).new
      end

      def tool_classes
        raise NotImplementedError
      end
    end
  end
end
