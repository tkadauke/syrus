module Incidents
  # Filter the visible projection, since areas, recurrence and duties depend
  # on target permissions and current outcomes outside the incident table.
  class Report
    Ast = Syrus::Host::Filters::Ast
    GROUPS = %w[active planned approvals reviews outstanding overdue unassigned cancelled accepted_risk].freeze
    PAGE_SIZE = 25

    def initialize(user, policy, params)
      @user = user
      @policy = policy
      @targets = WorkTargets.new(user, policy)
      @today = Time.current.in_time_zone(user.time_zone).to_date
      @mine = params[:mine] == "1"
      @group = GROUPS.include?(params[:group]) ? params[:group] : "active"
      @offset = [ params[:page].to_s.to_i - 1, 0 ].max * PAGE_SIZE
      @counts = GROUPS.index_with(0)
      @rows = []
      @impact = ImpactReport.new
      @filter = parse(params[:q])
    end

    def call(scope)
      scope.find_in_batches(batch_size: 200, order: :desc) { |batch| process(batch) }
      { counts: @counts, rows: @rows, group: @group, impact: @impact.payload,
        filter: Ast.serialize(@filter), offset: @offset, page_size: PAGE_SIZE }
    end

    private

    def parse(raw)
      Ast.parse(Syrus::Host::Filters::QueryParam.decode(raw))
    rescue ArgumentError
      Ast::EMPTY
    end

    def matches?(node, fields)
      case node
      when Ast::AndNode then node.children.all? { |child| matches?(child, fields) }
      when Ast::OrNode then node.children.any? { |child| matches?(child, fields) }
      when Ast::NotNode then !matches?(node.child, fields)
      when Ast::Chip
        return false unless node.value.is_a?(String)
        return fields["area"].any? { |area| area.downcase.include?(node.value.downcase) } if node.field == "area" && node.op == "contains"

        node.op == "is" && fields[node.field] == node.value
      end
    end

    def process(batch)
      ids = batch.map(&:id)
      responders = Responder.where(incident_id: ids, user_id: @user.id).pluck(:incident_id).to_set
      approvals = pending_approvals(ids, responders)
      events = DecisionEvent.where(result_incident_id: ids, outcome: %w[accepted recorded])
        .order(:id).preload(:decision_request).group_by(&:result_incident_id)
      areas, recurring, work = targets_for(ids)
      batch.each do |record|
        responding = responders.include?(record.id) || record.lead_user_id == @user.id
        items = work.fetch(record.id, [])
        if @mine
          items = items.select { |item| item[:owner_user_id] == @user.id || (responding && !item[:owner_user_id]) }
          next unless responding || items.any?
        end
        history = events.fetch(record.id, []).map(&:decision_request)
        project(record, history, areas[record.id].uniq, recurring.include?(record.id), responding, approvals[record.id], items)
      end
    end

    def pending_approvals(ids, responders)
      pending = DecisionRequest.pending.where(incident_id: ids).with_readable_target(@policy.repositories).to_a
      if @mine
        eligibility = DecisionPage::Eligibility.new(@user, true, pending)
        pending.select! { |row| responders.include?(row.incident_id) && eligibility.eligible?(row) }
      end
      pending.group_by(&:incident_id)
    end

    def project(record, history, names, recurrence, responding, approvals, items)
      last = history.last
      state = last ? DecisionPolicy.for(last.action).new(record, last.proposal).resulting_state : (record.planned? ? "scheduled" : "active")
      return unless matches?(@filter, "level" => record.level, "state" => state, "area" => names, "recurring" => recurrence.to_s)

      unless record.planned?
        intervals = [ { started_at: record.intake&.dig("started_at") } ]
        history.each { |row| ResponseHistory.advance(intervals, row) }
        @impact.add(record, intervals, names, recurrence)
      end
      @record = record
      @state = state
      if !@mine || responding
        add("planned", window: record.intake&.dig("window_start")) if record.planned? && state != "completed"
        add("active") if !record.planned? && %w[active mitigated].include?(state)
        add("reviews") if state == "resolved"
      end
      approvals&.each { |row| add("approvals", action: row.action) }
      items.each { |item| classify(item) }
    end

    def targets_for(ids)
      areas = Hash.new { |hash, id| hash[id] = [] }
      memberships = IncidentRepository.where(incident_id: ids, repository_id: @policy.repositories.select(:id))
      slugs = @policy.repositories.where(id: memberships.select(:repository_id)).to_h { |repo| [ repo.id, repo.slug ] }
      memberships.pluck(:incident_id, :repository_id).each { |id, repo| areas[id] << slugs.fetch(repo) }
      recurrence_links = WorkLink.active.where(incident_id: ids, relationship: "recurred_from", target_type: "incident")
        .pluck(:incident_id, :target_ref)
      canonical = @policy.canonical_ids_for(recurrence_links.map(&:last).uniq)
      recurring = recurrence_links.filter_map do |source, ref|
        destination = canonical[ref.to_i]
        source if destination && destination != source
      end.to_set
      jobs = []
      by_link = {}
      links = WorkLink.active.where(incident_id: ids, relationship: %w[affected prevents],
        target_type: %w[repository component path job])
      links.group_by(&:target_type).each do |type, rows|
        targets = @targets.resolve_many(type, rows.map(&:target_ref))
        rows.each do |row|
          target = targets[row.target_ref] || next
          areas[row.incident_id] << target[:title] if row.relationship == "affected"
          next unless type == "job" && row.relationship == "prevents"

          by_link[row.id] = row.incident_id
          jobs << { id: row.id, relationship: row.relationship, target_type: type, target_ref: row.target_ref, target: target }
        end
      end
      items = FollowUp.where(incident_id: ids)
      standalone = items.where(work_link_id: nil).pluck(:id, :incident_id).to_h
      projected = Work.follow_ups(items, jobs, @targets, @policy)
      work = projected.group_by { |item| item[:link_id] ? by_link[item[:link_id]] : standalone[item[:id]] }
      [ areas, recurring, work ]
    end

    def classify(item)
      detail = item.slice(:status, :job_id, :due_on, :owner_user_id)
      add("accepted_risk", detail) if item[:status] == "accepted_risk"
      return unless item[:outstanding]

      add("outstanding", detail)
      add("cancelled", detail) if item[:status] == "cancelled"
      add("unassigned", detail) unless item[:owner_user_id]
      add("overdue", detail) if item[:due_on] && item[:due_on] < @today
    end

    def add(group, fields = {})
      index = @counts[group]
      @counts[group] += 1
      return unless group == @group && index.between?(@offset, @offset + PAGE_SIZE - 1)

      @rows << fields.merge(display_id: @record.display_id, title: SharedText.redact(@record.title), level: @record.level, state: @state)
    end
  end
end
