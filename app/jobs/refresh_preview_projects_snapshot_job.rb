class RefreshPreviewProjectsSnapshotJob < ApplicationJob
  queue_as :polling

  def perform(job_id)
    job = Job.find_by(id: job_id)
    App::PreviewProjectsSnapshot.refresh!(job) if job
  end
end
