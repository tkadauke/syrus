module MobileDevices
  # Builds the versioned, allowlisted action contract consumed by native apps.
  # Eligibility deliberately reuses the same policy and state predicates as
  # the Job detail UI so a push never advertises an action the page would hide.
  class NotificationActions
    VERSION = 1
    CATEGORY_PREFIX = "SYRUS_ACTIONS_V1"

    def initialize(notification)
      @notification = notification
      @user = notification.user
      @job = notification.job
    end

    def as_json
      actions = eligible_actions
      return if actions.empty?

      {
        version: VERSION,
        server_origin: server_origin,
        category: ([ CATEGORY_PREFIX ] + actions.map { |action| action.fetch(:id).upcase }).join("_"),
        actions: actions
      }
    end

    private

    attr_reader :notification, :user, :job

    def eligible_actions
      return [] unless job && JobPolicy.new(user, job).show?

      [ open_job, view_pr, approve, retry_job ].compact
    end

    def open_job
      { id: "open_job", kind: "navigation", entity: "job", entity_id: job.id.to_s, path: "/jobs/#{job.id}" }
    end

    def view_pr
      return if notification.pr_url.blank?

      { id: "view_pr", kind: "navigation", entity: "pull_request", entity_id: pr_identifier, url: notification.pr_url }
    end

    def approve
      return unless writable?
      return unless job.implemented? && !job.approved? && !job.investigation?
      return unless job.can_add_job_approval?(user)

      { id: "approve", kind: "confirmation", entity: "job", entity_id: job.id.to_s }
    end

    def retry_job
      return unless writable?
      retry_actions = App::JobRetryActions.for(job)
      return unless retry_actions[:implementation].present? || retry_actions[:failed_step].present?

      { id: "retry", kind: "confirmation", entity: "job", entity_id: job.id.to_s }
    end

    def writable?
      @writable ||= JobPolicy.new(user, job).write?
    end

    def pr_identifier
      (job.pr_number || job.external_pr_number).to_s
    end

    def server_origin
      options = Rails.application.config.action_mailer.default_url_options || {}
      host = options.fetch(:host).to_s
      return host.delete_suffix("/") if host.match?(%r{\Ahttps?://})

      protocol = options[:protocol] || "http"
      port = options[:port]
      "#{protocol}://#{host}#{port ? ":#{port}" : ""}"
    end
  end
end
