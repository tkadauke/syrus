module Incidents
  class Delivery
    def self.dedupe_key(identity) = "incidents:#{identity}"

    def initialize(user, preference = nil)
      @user = user
      @preference = preference
      @scope = Policy.new(user, delegated_repository_ids: nil)
    end

    def activity(incident, notices, responder, subscriber, visible_ids, repository)
      assignments = []
      approval_ids = []
      requests = notices.filter_map(&:decision_request).select(&:incident_id)
      restricted = requests.select { |row| row.proposal["canonical_id"] || row.proposal["repository_id"] }
      readable = DecisionRequest.where(id: restricted.map(&:id)).with_readable_target(@scope.repositories).pluck(:id)
      hidden = (restricted.map(&:id) - readable).to_set
      approvals = DecisionPage::Eligibility.new(@user, responder, requests)
      outstanding = nil
      topics = notices.filter_map do |notice|
        next if notice.actor_id == @user.id
        if notice.mention_id
          next notice.topic if notice.mention&.user_id == @user.id
          next
        end
        if notice.follow_up_id
          next unless notice.follow_up&.owner_user_id == @user.id

          outstanding ||= Work.outstanding_for(@user, @scope, incident).pluck(:id).to_set
          next unless outstanding.include?(notice.follow_up_id)

          assignments << notice.follow_up_id
          next notice.topic
        end
        request = notice.decision_request
        next if hidden.include?(notice.decision_request_id)
        if notice.topic == "approval"
          next unless responder && responder.created_at <= notice.created_at
          next if request.decision || !approvals.eligible?(request)

          approval_ids << request.id
          next notice.topic
        end
        next notice.topic if responder && responder.created_at <= notice.created_at
        next "assignment" if incident.lead_user_id == @user.id && request&.action == "file"
        next unless notice.milestone
        next notice.topic if subscriber && subscriber.created_at <= notice.created_at
        if @preference && @preference.updated_at <= notice.created_at
          next notice.topic if @preference.matches?(incident, visible_ids)
        end
        nil
      end
      return if topics.empty?

      body = topics.uniq.map { |key| message(key) }.join(" · ")
      deliver(incident, "events:#{incident.id}:#{notices.first.batch_id}", body,
        { assignments: assignments, approvals: approval_ids }, repository: repository)
    end

    def reminder(incident, identity, topic, digest: nil)
      @preference = Preference.for(@user)
      body = digest ? message(topic, total: digest.values.sum(&:size)) : message(topic)
      # Resolve one accessible incident to reach the plugin. The digest
      # projection rechecks all referenced work together across incidents.
      references = digest ? { digest: identity, items: digest.values.flatten } : { reminder: identity }
      return unless deliver(incident, identity, body, references, digest: digest.present?)

      ReminderReceipt.create_or_find_by!(identity: identity)
    end

    private

    def message(topic, **values)
      I18n.t("incidents.notifications.#{topic}", locale: @user.locale, **values)
    end

    def deliver(incident, key, body, references, digest: false, repository: nil)
      return unless Incidents.enabled?

      repository ||= @scope.repositories_for(incident).order(:id).first
      return unless repository

      Syrus::Host::NotificationService.create_for(user: @user, kind: "incident_activity",
        repository: repository, dedupe_key: self.class.dedupe_key(key), body: body, delivery_scope: { incident.display_id => references },
        target_path: digest ? "/incidents?overdue=1" : incident.web_path, channels: @preference&.channels)
      true
    end
  end
end
