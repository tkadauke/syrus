# Runs AbandonedJobCleanup once a Job closes without delivering its work.
# Enqueued after commit, with a short delay so a cancelled agent that is still
# shutting down has stopped pushing before its branch is considered.
class AbandonedJobCleanupJob < ApplicationJob
  queue_as :cleanup

  DELAY = 1.minute

  def perform(job_id)
    job = Job.find_by(id: job_id)
    AbandonedJobCleanup.call(job: job) if job
  end
end
