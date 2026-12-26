module BranchCleanup
  # Files whose remote-branch deletion decisions are covered by
  # formal/SyrusModel/BranchCleanup.lean. This is intentionally an allowlist:
  # adding a deletion call requires extending the model and its fixture first.
  module Mirrors
    FILES = %w[
      app/jobs/grace_period_expiry_job.rb
      app/jobs/poll_pull_request_job.rb
      app/services/branch_cleanup/reconciler.rb
      app/services/github_client.rb
      app/services/merge_train_failure_handler.rb
      app/services/merge_train_member_landed_cleanup.rb
      app/services/reset_jobs/operation.rb
      app/services/steps/auto_merge.rb
      app/services/steps/merge_train_land.rb
    ].freeze
  end
end
