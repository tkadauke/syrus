module OperatorBriefing
  module StepToolPolicy
    class GenerateRun < Base
      def tool_classes
        [
          Tools::SubmitBriefingBlockTool,
          Tools::ReadBriefingGitDiffTool,
          Tools::ListRecentWorkflowsTool
        ]
      end
    end
  end
end
