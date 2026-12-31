require "digest"

module Incidents
  class Reminders
    def initialize(now)
      @now = now
      @settings = Syrus::Host::PluginSettings.for("incidents")
      urgent = setting("urgent_review_days", 2)
      @review_days = { "L1" => urgent, "L2" => urgent, "L3" => setting("l3_review_days", 7) }
      @intervals = { "L1" => setting("l1_minutes", 30), "L2" => setting("l2_minutes", 120) }
    end

    def call
      Incident.canonical.find_in_batches(batch_size: 200) do |batch|
        return unless Incidents.enabled?

        without_receipts(deadlines(batch)) do |identity, (lead, incident, topic)|
          Delivery.new(lead).reminder(incident, identity, topic)
        end
      end
      overdue = FollowUp.where(disposition: nil, due_on: ...(@now.utc.to_date + 1))
      Syrus::Host::Users.where(id: overdue.select(:owner_user_id)).find_in_batches(batch_size: 200) do |users|
        return unless Incidents.enabled?

        pending = users.index_by { |user| digest_identity(user) }
        without_receipts(pending) { |identity, user| digest(user, identity) }
      end
    end

    # The receipt records enqueueing. At transport time recompute the same
    # deadline without consuming a receipt or scheduling another notification.
    def current?(incident, user, identity)
      return false if incident.merged_into_id

      deadlines([ incident ])[identity]&.first&.id == user.id
    end

    def current_digest?(user, identity, item_ids)
      return false unless identity == digest_identity(user)

      visible = overdue_items(user).values.flatten
      (item_ids - visible).empty?
    end

    private

    def setting(key, fallback)
      value = @settings[key].to_i
      value.positive? ? value : fallback
    end

    # Bound work per tick by loading the last transition and update clocks
    # in batches. Drafts, comments and pending requests never reset a clock.
    def deadlines(batch)
      ids = batch.map(&:id)
      transitions = DecisionEvent.where(result_incident_id: ids, outcome: %w[accepted recorded])
        .group(:result_incident_id).maximum(:id)
      latest = DecisionEvent.where(id: transitions.values).preload(:decision_request).index_by(&:result_incident_id)
      responses = DecisionEvent.joins(:decision_request).where(outcome: %w[accepted recorded],
        incident_decision_requests: { incident_id: ids, action: %w[update reopen mitigate reactivate activate] })
      anchors = responses.group("incident_decision_requests.incident_id").maximum(:created_at)
      # Partial updates preserve an explicit deadline. Clearing it or reopening
      # starts a fresh interval.
      schedules = responses.where("incident_decision_requests.action = 'reopen' OR json_extract(incident_decision_requests.proposal, '$.next_update') IS NOT NULL")
        .group("incident_decision_requests.incident_id").maximum(:id)
      explicit = DecisionEvent.where(id: schedules.values).joins(:decision_request)
        .pluck("incident_decision_requests.incident_id", "incident_decision_requests.proposal").to_h
      coworkers = CoworkerResponder.where(incident_id: ids).index_by { |row| [ row.incident_id, row.coworker_id ] }
      leads = batch.to_h do |record|
        [ record.id, record.lead_user_id || coworkers[[ record.id, record.lead_coworker_id ]]&.user_id ]
      end
      users = Syrus::Host::Users.where(id: leads.values.compact.uniq).index_by(&:id)
      pending = {}
      batch.each do |incident|
        lead = users[leads[incident.id]]
        next unless lead

        transition = latest[incident.id]
        request = transition&.decision_request
        state = DecisionPolicy.for(request.action).new(incident, request.proposal).resulting_state if request
        next if %w[completed reviewed].include?(state)

        if state == "resolved"
          identity = review_identity(incident, lead, transition)
          topic = "review"
        else
          anchor = anchors[incident.id] || incident.created_at
          identity = update_identity(incident, lead, anchor, explicit.dig(incident.id, "next_update").presence)
          topic = "update"
        end
        pending[identity] = [ lead, incident, topic ] if identity
      end
      pending
    end

    def without_receipts(pending)
      ReminderReceipt.where(identity: pending.keys).pluck(:identity).each { |key| pending.delete(key) }
      pending.each { |key, value| yield key, value }
    end

    def update_identity(incident, lead, anchor, explicit)
      interval = @intervals[incident.level]
      return unless explicit || interval

      due = explicit ? Time.zone.rfc3339(explicit) : anchor + interval.minutes
      return if @now < due

      # Keep existing receipts and distinguish deadlines at full precision.
      # The prefixed notification key must also fit the 191-byte budget.
      identity = "#{lead.id}:update:#{incident.id}:#{due.to_r}"
      return identity if Delivery.dedupe_key(identity).bytesize <= 191

      Digest::SHA256.hexdigest(identity)
    end

    def review_identity(incident, lead, resolution)
      days = @review_days.fetch(incident.level)
      due = resolution.created_at.in_time_zone(lead.time_zone)
      return if days > (@now.in_time_zone(lead.time_zone).to_date - due.to_date).to_i

      days.times do
        due = due.advance(days: 1)
        due = due.advance(days: 1) while due.on_weekend?
      end
      return if @now < due

      "#{lead.id}:review:#{resolution.id}"
    end

    def digest_identity(user) = "#{user.id}:digest:#{@now.in_time_zone(user.time_zone).to_date}"

    def overdue_items(user)
      scope = Policy.new(user, delegated_repository_ids: nil)
      Work.overdue_by_incident(user, scope, @now.in_time_zone(user.time_zone).to_date)
    end

    def digest(user, identity)
      overdue = overdue_items(user)
      return if overdue.empty?

      Delivery.new(user).reminder(overdue.keys.first, identity, "digest", digest: overdue)
    end
  end
end
