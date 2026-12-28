module OperatorBriefing
  module StepToolPolicy
    class DiveInvestigate < Base
      def tool_classes
        [ Tools::ReadBriefingTool ]
      end
    end
  end
end
