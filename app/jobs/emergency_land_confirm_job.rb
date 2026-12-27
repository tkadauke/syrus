class EmergencyLandConfirmJob < ApplicationJob
  SOURCE = "emergency_land_result"

  queue_as :chat
  discard_on ActiveRecord::RecordNotFound

  def perform(pending_action_id)
    direct_capture_created = false
    merge_completed = false
    action = ChatPendingAction.find(pending_action_id)
    return unless action.confirming?

    payload = action.payload.to_h
    chat = action.chat_session
    user = action.user
    repository = if payload["repository_id"].present?
      user.repositories.active.find(payload.fetch("repository_id"))
    else
      user.repositories.active.find(Job.find(payload.fetch("job_id")).repository_id)
    end

    raise ArgumentError, "Emergency land is not enabled on this instance" unless Feature.emergency_land_enabled?
    raise ArgumentError, "emergency_land is only available in Coding Mode chat sessions" unless chat.coding?
    raise ArgumentError, "Emergency land requires repository admin permissions" unless EmergencyLand::Permission.granted?(user: user, repository: repository)

    action.update_confirmation_progress!("running", "Capturing and emergency landing the confirmed change...")
    if payload["job_id"].present?
      job = existing_job!(payload, repository)
      eligibility = EmergencyLand::Eligibility.call(
        chat_session: chat, job: job, repository: repository,
        branch_name: payload["branch_name"], title: payload["title"], description: payload["description"]
      )
      availability = Repairs::Availability.check(job, :emergency_land, eligibility: eligibility)
      unless availability.available?
        raise PendingActions::PreconditionMoot.new(eligibility.message, reason_code: availability.reason_code)
      end
    else
      job = capture_direct_job!(payload, chat, user, repository, action)
      direct_capture_created = true
    end
    expected_sha = payload.fetch("head_sha")
    if direct_capture_created && !snapshot_sha_matches?(job.emergency_land_source_sha, expected_sha)
      raise ArgumentError, "The confirmed head moved from #{expected_sha} to #{job.emergency_land_source_sha}; request a new emergency-land confirmation."
    end
    result = EmergencyLand::Lander.land(job: job, user: user, expected_sha: direct_capture_created ? job.emergency_land_source_sha : expected_sha)
    if result.refused?
      raise PendingActions::PreconditionMoot.new(result.message, reason_code: :github_not_mergeable)
    end
    raise StandardError, result.message if result.failure?
    merge_completed = true

    action.complete_confirmation!(result.job)
    post_message!(chat, "Emergency landed #{result.job.slug} from #{result.job.emergency_land_source_sha} via PR ##{result.pr_number}.")
  rescue StandardError => e
    merge_completed ||= e.is_a?(EmergencyLand::Lander::MergeCompletedError)
    Rails.logger.error("[EmergencyLandConfirmJob] action=#{pending_action_id} merge_completed=#{merge_completed} #{e.class}: #{e.message}")
    unless merge_completed
      job.force_fail! if direct_capture_created && job&.may_force_fail?
      action&.fail_confirmation!(e) if action&.confirming?
    else
      complete_after_merge(action, job) if action&.confirming?
    end
    report_failure(chat, merge_completed: merge_completed, error: e) if chat
  end

  private

  def snapshot_sha_matches?(actual, expected)
    actual.to_s == expected.to_s
  end

  def report_failure(chat, merge_completed:, error:)
    post_message!(chat, "Emergency land #{merge_completed ? 'completed, but follow-up reporting failed' : 'failed'}: #{error.message}")
  rescue StandardError => report_error
    Rails.logger.error("[EmergencyLandConfirmJob] failed to report outcome: #{report_error.class}: #{report_error.message}")
  end

  def complete_after_merge(action, job)
    action.complete_confirmation!(job)
  rescue StandardError => completion_error
    Rails.logger.error("[EmergencyLandConfirmJob] failed to finalize completed confirmation: #{completion_error.class}: #{completion_error.message}")
  end

  def existing_job!(payload, repository)
    job = repository.jobs.find(payload.fetch("job_id"))
    branch = GitBranchName.normalize(payload["branch_name"])
    raise ArgumentError, "branch_name must match #{job.slug}'s recorded branch #{job.branch_name}" if branch.present? && branch != job.branch_name
    job
  end

  def capture_direct_job!(payload, chat, user, repository, action)
    branch = payload["branch_name"].to_s
    handoff_branch = "syrus/chat-#{chat.id}-emergency-#{action.id}"
    snapshot = CodingHandoffCapture.capture!(chat_session: chat, repository: repository, user: user,
      source_branch: branch, handoff_branch: handoff_branch)

    user.jobs.create!(repository: repository, kind: "direct", issue_title: payload.fetch("title"),
      issue_body: payload.fetch("description"), branch_name: snapshot.fetch("handoff_branch"),
      emergency_land_source_sha: snapshot.fetch("head_sha"), state: "implemented")
  end

  def post_message!(chat, text)
    message = chat.messages.create!(role: "system", content: { "text" => text, "source" => SOURCE })
    chat.update!(last_message_at: Time.current)
    ChatTurnJob.perform_later(chat.id, message.id)
  end
end
