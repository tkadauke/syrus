module Incidents
  class Delivery
    def initialize(user)
      @user = user
      @scope = Policy.new(user, delegated_repository_ids: nil)
    end

    def activity(incident, notices)
      visible_ids = @scope.repositories_for(incident).pluck(:id)
      return if visible_ids.empty?

      responder = Responder.find_by(incident: incident, user_id: @user.id)
      subscriber = Subscription.find_by(incident: incident, user_id: @user.id)
      watch = preference.matches?(incident, visible_ids)
      topics = notices.filter_map do |notice|
        next if notice.actor_id == @user.id
        if notice.mention_id
          next notice.topic if notice.mention&.user_id == @user.id
          next
        end
        if notice.follow_up_id
          next notice.topic if notice.follow_up&.owner_user_id == @user.id && outstanding(incident).any? { |item| item[:id] == notice.follow_up_id }
          next
        end
        request = notice.decision_request
        next if request && request.incident_id && !request.policy.visible?(@user)
        next if notice.topic == "approval" && (request.decision || !request.policy.eligible?(@user))
        next notice.topic if responder && responder.created_at <= notice.created_at
        next "assignment" if incident.lead_user_id == @user.id && request&.action == "file"
        next unless notice.milestone
        next notice.topic if subscriber && subscriber.created_at <= notice.created_at
        next notice.topic if watch && preference.updated_at <= notice.created_at
      end
      return if topics.empty?

      body = topics.uniq.map { |key| message(key) }.join(" · ")
      deliver(incident, "events:#{incident.id}:#{notices.first.id}", body)
    end

    def outstanding(incident)
      Work.outstanding_for(@user, @scope, incident)
    end

    def reminder(incident, key, topic, digest_slugs: nil, **values)
      identity = "#{@user.id}:#{key}"
      return if ReminderReceipt.exists?(identity: identity)
      return unless deliver(incident, identity, message(topic, **values), digest_slugs: digest_slugs)

      ReminderReceipt.create_or_find_by!(identity: identity)
    end

    private

    def preference = @preference ||= Preference.for(@user)

    def message(topic, **values)
      I18n.t("incidents.notifications.#{topic}", locale: @user.locale, **values)
    end

    def deliver(incident, key, body, digest_slugs: nil)
      return unless Incidents.enabled?

      repository = @scope.repositories_for(incident).order(:id).first
      return unless repository

      Syrus::Host::NotificationService.create_for(user: @user, kind: "incident_activity",
        repository: repository, dedupe_key: "incidents:#{key}", body: body,
        delivery_slugs: digest_slugs || [ incident.display_id ],
        target_path: digest_slugs ? "/incidents?overdue=1" : incident.web_path, channels: preference.channels)
      true
    end
  end
end
