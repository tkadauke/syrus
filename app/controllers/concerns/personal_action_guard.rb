# Action requests carry the account and reviewed revision to the same endpoint
# as the owner's form. Keep the lock through the controller's policy and write.
module PersonalActionGuard
  extend ActiveSupport::Concern

  included do
    around_action :guard_personal_action, if: -> { params.key?(:action_account) }
  end

  private

  def guard_personal_action
    return stale_personal_action if current_invocation_context || Current.user.id.to_s != params[:action_account]

    ApplicationRecord.transaction do
      Current.user.reload(lock: true)
      if personal_action_current?
        yield
      else
        stale_personal_action
      end
    end
  end

  def stale_personal_action
    render_error("stale_action", I18n.t("personal_actions.stale"), status: :conflict)
  end

  def reviewed?(record)
    record && Actions::Providers::Personal.revision(record) == params[:action_revision]
  end

  def managed_team(id)
    team = Team.lock.find_by(id: id)
    team if team && TeamPolicy.new(Current.user, team).write?
  end
end
