module Incidents
  class ActionProvider
    KEY = "response"
    READ = %w[copyId copyLink preferences download].freeze
    PARTICIPANT = %w[upload connect promote respond attach].freeze
    RESPONDER = %w[link followUp post manage propose reviewDecision draft request resolve].freeze

    def self.filing?(user)
      Policy.new(user).repositories.where(id: Syrus::Host::RepositoryRecord.writable_by(user).select(:id)).exists?
    end

    # Drafts and pending decisions can change without touching the incident.
    def self.revisions(records)
      ids = records.map(&:id)
      latest = DecisionEvent.joins(:decision_request).where(incident_decision_requests: { incident_id: ids })
        .group("incident_decision_requests.incident_id").maximum("incident_decision_events.id")
      team = ParticipationEvent.where(incident_id: ids).where.not(operation: %w[subscribe unsubscribe]).group(:incident_id).maximum(:id)
      records.to_h do |record|
        [ record.id, Digest::SHA256.hexdigest([ record.id, record.updated_at.utc.iso8601(6), latest[record.id], team[record.id] ].to_json) ]
      end
    end

    def self.revision(record) = revisions([ record ]).fetch(record.id)

    def self.access_version(user)
      [ Responder.where(user_id: user.id), Syrus::Host::ChatSessions.groups_for(user) ].map do |scope|
        scope.order(:id).ids
      end
    end

    def self.discover(context)
      return {} unless Incidents.enabled? && Syrus::Host::Current.interactive_user == context.user

      new(context).discover
    end

    def self.lookup(key, query, context)
      new(context).lookup(key, query.strip.downcase)
    end

    def initialize(context)
      @context = context
      @user = context.user
      @policy = Policy.new(@user)
      @visible = @policy.scope
      @responding = @visible.canonical.where(id: Responder.where(user_id: @user.id).select(:incident_id))
    end

    def discover
      result = self.class.filing?(@user) ? { "file" => true, "related" => true } : {}
      return result if @context.cancelled?

      current = @context.current
      if current&.dig(:type) == "incident"
        record = find(current[:id])
        if record && self.class.revision(record) == current[:revision]
          result.merge!(availability(record))
          result["unlink"] = true if result["link"] && selected_link?(record)
        end
      elsif @visible.exists?
        available_scopes.each_key { |key| result[key] = true }
      end
      result["message"] = true if selected_message?
      result
    end

    def lookup(key, term)
      scope = scopes[key]
      return [] unless scope && !@context.cancelled?

      number = term[/\A(?:inc[- ]?)?([1-9]\d{0,17})\z/, 1]
      title = Incident.arel_table[:navigation_title]
      matches = scope.where(title.matches("%#{Incident.sanitize_sql_like(term, "!")}%", "!"))
      matches = matches.or(scope.where(id: number)).order(Incident.arel_table[:id].eq(number).desc) if number
      records = matches.order(id: :desc).limit(@context.limit).to_a
      states = Incident.decision_states(records)
      revisions = self.class.revisions(records)
      records.filter_map do |record|
        break [] if @context.cancelled?
        next unless lifecycle(key, record, states[record.id]) == true
        next if key == "reviewDecision" && !pending?(record)
        next if key == "request" && !ready?(record)

        { type: "incident", id: record.display_id, revision: revisions.fetch(record.id),
          label: "#{record.display_id} · #{SharedText.redact(record.title)}".truncate(256) }
      end
    end

    private

    def find(reference)
      @visible.find_by(id: reference.delete_prefix("INC-")) if reference.match?(/\AINC-[1-9]\d{0,17}\z/)
    end

    def scopes
      @scopes ||= begin
        open_records = @visible.canonical
        writable = @policy.repositories.where(id: Syrus::Host::RepositoryRecord.writable_by(@user).select(:id))
        groups = Syrus::Host::ChatSessions.groups_for(@user)
        pending = DecisionRequest.pending.with_readable_target(@policy.repositories)
        READ.index_with { @visible }.merge(PARTICIPANT.index_with { open_records }, RESPONDER.index_with { @responding }).merge(
          "connect" => open_records.where.not(id: ChatLink.select(:incident_id)),
          "promote" => open_records.where(id: ChatLink.where(group_id: groups.select(:id)).select(:incident_id)),
          "respond" => open_records.where(id: Invitations.pending(@user).select(:incident_id)),
          "attach" => open_records.where.not(level: "L4").where(id: IncidentRepository.where(repository_id: writable.select(:id)).select(:incident_id)),
          "resolve" => @responding.where.not(level: "L4"),
          "reviewDecision" => @responding.where(id: pending.select(:incident_id)),
          "request" => @responding.where(id: DecisionRequest.where(action: "draft_review").select(:incident_id)),
          "download" => @visible.where(id: TimelineEntry.where.not(body: nil).where(id: Upload.select(:timeline_entry_id)).select(:incident_id))
        )
      end
    end

    def available_scopes(record = nil)
      checks = {}.compare_by_identity
      scopes.select do |_, scope|
        next false if @context.cancelled?

        checks.fetch(scope) { checks[scope] = record ? scope.exists?(id: record.id) : scope.exists? }
      end
    end

    def availability(record)
      state = record.decision_state
      rows = available_scopes(record).keys.filter_map do |key|
        next if key == "reviewDecision" && !pending?(record)

        [ key, lifecycle(key, record, state) ]
      end.to_h
      if rows["draft"] == true && !ready?(record)
        rows["request"] = I18n.t("incidents.action_review")
      end
      rows
    end

    def lifecycle(key, record, state)
      if %w[draft request].include?(key) && state != (record.planned? ? "completed" : "resolved")
        return I18n.t("incidents.action_resolve_first")
      end
      if %w[resolve attach].include?(key) && !%w[active mitigated].include?(state)
        return I18n.t("incidents.action_active")
      end
      true
    end

    def ready?(record)
      return false if DecisionRequest.pending.exists?(incident: record, action: "reopen")

      draft = DecisionPolicy::Review.new(record, {}).current
      return false unless draft && DecisionPolicy::Review.new(record, draft.proposal).required.all? { |field| draft.proposal[field].present? }

      record.planned? || Reviews.new(record.id).follow_up_available?
    end

    def pending?(record)
      page = DecisionPage.new(@user, incident: record, before: nil, history: false, pending: true)
      page.rows.any? { |row| page.eligible?(row) }
    end

    def selected_link?(record)
      target = @context.focus
      return false unless target && target[:type] == "incidentLink" && target[:revision] == @context.current[:revision]
      return false unless target[:id].match?(/\A[1-9]\d{0,17}\z/)

      link = WorkLink.active.find_by(incident: record, id: target[:id])
      link && WorkTargets.new(@user, @policy).resolve(link.target_type, link.target_ref)
    end

    def selected_message?
      target = @context.focus
      return false unless target && target[:type] == "incidentMessage"

      parts = /\A(INC-[1-9]\d{0,17}):([1-9]\d{0,17})(?::([1-9]\d{0,17}))?\z/.match(target[:id])
      return false unless parts && scopes["promote"].exists?(id: parts[1].delete_prefix("INC-"))

      GroupChat.new(parts[1]).selectable?(parts[2].to_i, parts[3]&.to_i)
    rescue ActiveRecord::RecordNotFound
      false
    end
  end
end
