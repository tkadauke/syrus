module Prompts
  # Canonical provider-neutral instructions shared by every implementation
  # origin. Callers own task context; this class owns the execution contract.
  class ImplementationContract
    CONTRACT_FILE = Rails.root.join("config/agent_prompts/implementation_contract.md").freeze

    def initialize(task_context:)
      @task_context = task_context
    end

    def to_s
      [
        @task_context.to_s.strip,
        GitSafety::TEXT,
        ShellCommandExecutionContract::TEXT,
        File.read(CONTRACT_FILE).strip
      ].compact_blank.join("\n\n")
    end
  end
end
