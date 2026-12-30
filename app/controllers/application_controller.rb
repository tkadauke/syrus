class ApplicationController < ActionController::Base
  include Authentication
  include PerformanceLoggingContext
  # Only allow modern browsers supporting webp images, web push, badges, CSS nesting, and CSS :has.
  allow_browser versions: :modern

  # A read request loads AppSetting.current from many unrelated places --
  # alerts, feature flags, plugin slots, every smart-folder count. Each
  # Rails.cache write clears Active Record's query cache, so without this a
  # dashboard chrome request read the singleton row 27 times. Writes are left
  # uncached so a request that changes settings never reads a stale copy.
  prepend_around_action :cache_app_setting_for_reads

  before_action :compute_system_alerts
  after_action :set_syrus_revision_header
  around_action :switch_locale
  helper_method :current_user, :default_chat_path

  private

  def cache_app_setting_for_reads(&action)
    return action.call unless request.get? || request.head?

    AppSetting.with_current_cache(&action)
  end

  # Populate the layout's alert banner area. Computed every request
  # rather than cached — alert sources are cheap (column reads) and
  # we want the banner to disappear the moment the operator fixes
  # the underlying problem (e.g. updates their GH token).
  def compute_system_alerts
    @system_alerts = SystemAlerts.active_for(user: Current.user)
  end

  def set_syrus_revision_header
    response.headers["X-Syrus-Revision"] = SyrusVersion.current
  end

  def switch_locale(&action)
    locale = Current.user&.locale.presence || I18n.default_locale
    I18n.with_locale(locale, &action)
  end

  def require_admin
    return if Current.user&.admin?
    redirect_to root_path, alert: t("application.admin_required")
  end

  def current_user
    Current.user
  end

  def default_chat_path
    return new_session_path unless Current.user

    chat_session = Current.user.accessible_chat_sessions
      .order(Arel.sql("last_message_at IS NULL ASC"), last_message_at: :desc, created_at: :desc, id: :desc)
      .first

    chat_session ? chat_path(chat_session) : dashboard_path
  end
end
