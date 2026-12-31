module Incidents
  class NotificationJob < Syrus::Host::BackgroundJob
    queue_as :control_plane

    def perform
      return unless Incidents.enabled?

      Incident.uncached do
        Incident.where(id: Notice.select(:incident_id)).find_each { |incident| drain(incident) }
        Reminders.new(Time.current).call
      end
    end

    private

    def drain(incident)
      notices = Notice.where(incident: incident).order(:id).preload(:mention, :follow_up, decision_request: :decision).to_a
      return if notices.empty?

      ids = Responder.where(incident: incident).pluck(:user_id)
      ids << incident.lead_user_id
      ids.concat(notices.filter_map { |row| row.mention&.user_id || row.follow_up&.owner_user_id })
      if notices.any?(&:milestone?)
        ids.concat(incident.subscriptions.pluck(:user_id))
        ids.concat(Preference.pluck(:user_id))
      end
      Syrus::Host::Users.where(id: ids.compact.uniq).find_each do |user|
        return unless Incidents.enabled?

        Delivery.new(user).activity(incident, notices)
      end
      Notice.where(id: notices.map(&:id)).delete_all
    end
  end
end
