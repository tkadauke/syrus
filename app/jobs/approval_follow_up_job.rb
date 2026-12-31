# What an approval sets off once it has committed: the GitHub review, then the
# landing -- a single-Job landing, or the merge train of an Epic whose last
# child this was. Jobs::ApprovalCommand used to run both inline, so the
# approver waited on three GitHub calls and, for an Epic's last child, on the
# whole train launch, which took ten seconds and more.
#
# One job keeps the review ahead of the landing, as it was inline. A person is
# waiting to see the landing start, hence the operator-action queue. If this
# job is lost, the landing tick still starts the landing; the review is not
# retried.
class ApprovalFollowUpJob < ApplicationJob
  queue_as :operator_actions
  # A caller may approve inside a transaction of its own; the job would find
  # the approval uncommitted and do nothing.
  self.enqueue_after_transaction_commit = true

  discard_on ActiveJob::DeserializationError

  def perform(job, approver)
    # The approval may have been withdrawn, or the Job closed, since it
    # committed; neither gets a review.
    return unless job.state.in?(%w[approved landing]) && job.approval_recorded? && !job.approval_withdrawn?

    # A retried run leaves no second review on this approval.
    unless job.approval_evidence.to_h["github_review_id"].present?
      # A failed review is logged there and does not hold the landing back.
      Job::ApprovalPropagator.approve(job, user: approver)
    end
    LandingQueueProcessor.try_land!(job.reload) if job.approved?
  end
end
