module BranchCleanup
  # Files whose remote-branch deletion decisions are covered by
  # formal/SyrusModel/BranchCleanup.lean. This is intentionally an allowlist:
  # adding a deletion call requires extending the model and its fixture first.
  module Mirrors
    FILES = %w[
      app/services/branch_cleanup/deletion_fence.rb
      app/services/branch_cleanup/reconciler.rb
      app/services/github_client.rb
      app/services/merge_train_failure_handler.rb
      app/services/reset_jobs/operation.rb
      app/services/steps/merge_train_land.rb
    ].freeze
  end
end
