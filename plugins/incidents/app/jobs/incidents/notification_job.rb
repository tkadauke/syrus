module Incidents
  class NotificationJob < Syrus::Host::BackgroundJob
    queue_as :control_plane

    def perform
      return unless Incidents.enabled?

      Incident.uncached do
        Incident.where(id: Notice.select(:incident_id)).find_in_batches(batch_size: 200) { |batch| drain(batch) }
        Reminders.new(Time.current).call
      end
    end

    private

    def drain(batch)
      # Freeze the boundary before any recipient can see a notification. A
      # concurrent insert waits for the next claim, even after a partial retry.
      scope = Notice.where(incident: batch)
      scope.where(batch_id: nil).update_all(batch_id: SecureRandom.uuid)
      groups = scope.where.not(batch_id: nil).order(:id).preload(:mention, :follow_up, decision_request: :decision)
        .group_by { |row| [ row.incident_id, row.batch_id ] }
      incidents = batch.index_by(&:id)
      links = IncidentRepository.where(incident: batch).pluck(:incident_id, :repository_id)
      repositories = links.group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
      records = Syrus::Host::RepositoryRecord.where(id: links.map(&:last).uniq).index_by(&:id)
      grants = DecisionPolicy.reader_grants(records.keys)
      responders = Responder.where(incident: batch).group_by(&:incident_id)
      subscribers = Subscription.where(incident: batch).group_by(&:incident_id)
      preferences = Preference.where(user_id: grants.keys).index_by(&:user_id)
      deliveries = Hash.new { |hash, uid| hash[uid] = [] }
      groups.each do |(id, _), notices|
        incident = incidents.fetch(id)
        team = responders.fetch(id, []).index_by(&:user_id)
        followers = subscribers.fetch(id, []).index_by(&:user_id)
        ids = team.keys + [ incident.lead_user_id ]
        ids.concat(notices.filter_map { |row| row.mention&.user_id || row.follow_up&.owner_user_id })
        if notices.any?(&:milestone?)
          ids.concat(followers.keys)
          preferences.each_value do |pref|
            ids << pref.user_id if pref.matches?(incident, grants.fetch(pref.user_id) & repositories.fetch(id, []))
          end
        end
        ids.uniq.each do |uid|
          visible_ids = repositories.fetch(id, []) & grants.fetch(uid, [])
          next if visible_ids.empty?

          deliveries[uid] << [ incident, notices, team[uid], followers[uid], visible_ids, records.fetch(visible_ids.min) ]
        end
      end

      # Keep the claimed rows until all recipients finish. Persisted notification
      # keys identify the recipients already processed if a later one fails.
      Syrus::Host::Users.where(id: deliveries.keys).find_each do |user|
        return unless Incidents.enabled?

        delivery = Delivery.new(user, preferences[user.id])
        deliveries.fetch(user.id).each { |args| delivery.activity(*args) }
      end
      Notice.where(id: groups.values.flatten.map(&:id)).delete_all if Incidents.enabled?
    end
  end
end
