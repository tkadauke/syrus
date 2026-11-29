module ManualAgenticRun
  class BaseSelection
    VALUES = %w[current_pr_branch fresh_checkout failed_workflow_workspace].freeze

    Result = Data.define(:artifacts, :valid_bases, :error, :message) do
      def success? = error.blank?
    end

    def self.for(name)
      {
        "current_pr_branch" => CurrentPrBranch,
        "fresh_checkout" => FreshCheckout,
        "failed_workflow_workspace" => FailedWorkflowWorkspace
      }.fetch(name.to_s, Unknown)
    end

    def initialize(job:, payload:)
      @job = job
      @payload = payload
    end

    def resolve
      raise NotImplementedError
    end

    private

    attr_reader :job, :payload

    def valid_bases
      VALUES
    end

    def error(code, message, bases: valid_bases)
      Result.new(artifacts: {}, valid_bases: bases, error: code, message: message)
    end
  end
end
