module JobActionReview
  extend ActiveSupport::Concern

  included do
    before_action :check_job_action, if: -> { params.key?(:action_account) }
  end

  private

  def check_job_action
    key = action_name == "open" ? "open_in_coding_mode" : action_name
    key = params[:command] if action_name == "action_review"
    job = find_readable_job_by_ref
    owner = Actions::Providers::JobLifecycle.new(job, Current.user)
    if current_invocation_context || params[:action_account].to_s != Current.user.id.to_s ||
        params[:expected_revision].to_s != job.entity_revision.to_s || owner.status(key) != true ||
        (action_name != "action_review" && !owner.valid_selection?(key, params))
      return render_error("stale_job", I18n.t("api.base.stale_job"), status: :conflict)
    end

    @job_action_options = owner.options(key) if action_name == "action_review"
  end
end
