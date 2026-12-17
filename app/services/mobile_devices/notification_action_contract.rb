module MobileDevices
  # Builds the versioned, allowlisted actions carried by an APNs notification.
  # Consequential actions only deep-link to the Job UI; the app never performs
  # the mutation from a notification response.
  class NotificationActionContract
    VERSION = 1
    CATEGORY_PREFIX = "SYRUS_ACTIONS_V1_".freeze

    def initialize(notification, user: notification.user)
      @notification = notification
      @user = user
    end

    def as_json
      actions = available_actions
      return if actions.empty?

      {
        version: VERSION,
        category: CATEGORY_PREFIX + actions.map { |action| action.fetch(:id).upcase }.join("_"),
        actions: actions
      }
    end

    private

    attr_reader :notification, :user

    def available_actions
      return [] unless job && JobPolicy.new(user, job).show?

      [ open_job, view_pr, approve, retry_job ].compact
    end

    def job = notification.job

    def open_job
      { id: "open_job", entity_id: job.id.to_s, target: notification.target_path.presence || "/jobs/#{job.id}" }
    end

    def view_pr
      url = notification.pr_url.presence || App::Presentation.job_pr_url(job) || App::Presentation.external_pr_url(job)
      return unless url&.match?(%r{\Ahttps://})

      { id: "view_pr", entity_id: job.id.to_s, target: url }
    end

    def approve
      return unless policy.review?
      return unless job.implemented? && !job.approved? && !job.investigation?
      return unless job.can_add_job_approval?(user)

      confirmation_action("approve")
    end

    def retry_job
      return unless policy.manage_execution?
      retry_actions = App::JobRetryActions.for(job)
      return if retry_actions[:implementation].blank? && retry_actions[:failed_step].blank?

      confirmation_action("retry")
    end

    def confirmation_action(id)
      { id: id, entity_id: job.id.to_s }
    end

    def policy = @policy ||= JobPolicy.new(user, job)
  end
end
