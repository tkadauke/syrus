module OperatorBriefing
  module StepToolPolicy
    class SubmitDiveReport < Base
      def tool_classes
        [
          Tools::ReadBriefingTool,
          Tools::ListBriefingTopicsTool,
          Tools::ReadBriefingTopicTool,
          Tools::SubmitDiveReportTool
        ]
      end
    end
  end
end
