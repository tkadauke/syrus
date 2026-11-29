module ManualAgenticRun
  class FreshCheckout < BaseSelection
    def resolve
      Result.new(
        artifacts: {
          "manual_agentic_run_base" => "fresh_checkout",
          "skip_existing_branch_checkout" => true
        },
        valid_bases: valid_bases,
        error: nil,
        message: "fresh checkout from #{job.effective_base_branch}"
      )
    end
  end
end
