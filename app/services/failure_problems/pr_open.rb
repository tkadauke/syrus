module FailureProblems
  # Compatibility parser for pr_open Runs recorded before JobPrLink became the
  # durable completion signal. New Runs reconcile from the link or Job column.
  module PrOpen
    extend FailureProblems::SourceParser
    module_function

    OPENED_PATTERN = /pr_open: opened PR #(?<number>\d+)/

    def legacy_number(run)
      run.job_logs.reorder(sequence: :desc).limit(200).pluck(:chunk).each do |chunk|
        match = chunk.to_s.match(OPENED_PATTERN)
        return match[:number].to_i if match
      end
      nil
    end
  end
end
