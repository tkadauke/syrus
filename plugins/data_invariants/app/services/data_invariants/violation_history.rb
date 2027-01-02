module DataInvariants
  class ViolationHistory
    LIMIT = ReadQueries::PAGE_SIZE

    def initialize(access)
      @access = access
      @views = access.views
    end

    def list(scope, before:)
      rows, cursor = page(scope, before)
      { violations: summaries(rows), next_before_id: cursor }
    end

    def detail(record, before:, related_before:, jobs_before:)
      related, more = page(@views.violations.where(fingerprint: record.fingerprint, rule_id: record.rule_id)
        .where.not(id: record.id), related_before)
      summary, *episodes = summaries([ record, *related ])
      check_access = @views.accessible_rules("checks").exists?(id: record.rule_id)
      summary.merge!(can_view_rule: @views.rules.exists?(id: record.rule_id), checks: check_access,
        decide: !record.resolved_at && !record.disposition && @access.actions.allowed?(:acknowledge, target: record.rule.target),
        recheck_version: recheck_version(record), disposition_reason: record.disposition_reason,
        disposition_at: record.disposition_at, evidence: ReadQueries.mask(record.current_evidence))
      basis = /\A(targeted|complete) check (\d+)\z/.match(record.resolution_reason)
      if basis && record.resolved_at
        summary[:basis] = basis[1]
        summary[:resolution_check] = basis[2].to_i if check_access && record.rule.checks.exists?(id: basis[2])
      end
      jobs = ReadQueries.new(@views, violation_id: record.id, before_id: jobs_before).list_data_invariant_job_links
      { violation: summary, filing: JobFiling.new(record.rule, @access.context).preview(record.id), episodes: episodes, related_before: more, jobs: jobs[:job_links],
        jobs_before: jobs[:next_before_id] }.merge(events(record, before, check_access))
    end

    def recheck_version(record, version: record.rule.active_version)
      rule = record.rule
      return unless observable?(record, rule, version) && version.id == rule.active_version_id
      return unless runnable?(rule.target)

      rule.active_version_id
    end

    private

    def runnable?(target)
      @runnable ||= {}
      @runnable.fetch(target.id) do
        @runnable[target.id] = begin
          @access.actions.authorize_target!(target, :run)
          target.database(context: @access.context).authorize_execution!(@access.context)
          true
        rescue Database::Rejected, ActiveRecord::RecordNotFound
          false
        end
      end
    end

    def page(scope, before)
      scope = scope.where(id: ...before) if before
      rows = scope.select(:id, :rule_id, :target_id, :fingerprint, :identity_generation, :first_detected_at,
        :last_detected_at, :detection_count, :disposition, :resolved_at).order(id: :desc).limit(LIMIT + 1).to_a
      [ rows.take(LIMIT), rows[LIMIT] && rows[LIMIT - 1].id ]
    end

    def observable?(row, rule, version)
      rule.enabled? && row.target_id == rule.target_id &&
        version&.evaluation&.fetch("identity_generation", nil) == row.identity_generation
    end

    def summaries(rows)
      return [] if rows.empty?

      # The first episode ID is stable and safe to display. Never expose
      # encrypted identity values or the deterministic database fingerprint.
      history = @views.violations.where(fingerprint: rows.map(&:fingerprint)).group(:fingerprint)
      first = history.minimum(:id)
      claims = history.where(disposition: "prevention_claimed").minimum(:id)
      rules = Rule.where(id: rows.map(&:rule_id)).index_by(&:id)
      names = @views.rules.where(id: rules.keys).pluck(:id, :name).to_h
      versions = RuleVersion.select(:id, :evaluation).where(id: rules.values.map(&:active_version_id)).index_by(&:id)
      latest = Check.where(id: Check.where(rule_id: rules.keys).group(:rule_id).select("MAX(id)")).index_by(&:rule_id)
      rows.map do |row|
        rule = rules.fetch(row.rule_id)
        check = latest[rule.id]
        claim = claims[row.fingerprint]
        { id: row.id, rule_id: row.rule_id, rule_name: names[row.rule_id], identity: first.fetch(row.fingerprint), generation: row.identity_generation,
          first_detected_at: row.first_detected_at, last_detected_at: row.last_detected_at, detection_count: row.detection_count,
          disposition: row.disposition, resolved_at: row.resolved_at, prior_claim: claim && claim < row.id ? claim : nil,
          suspended: !observable?(row, rule, versions[rule.active_version_id]),
          unknown: !check || check.rule_version_id != rule.active_version_id || check.outcome == "unknown" }
      end
    end

    def events(record, before, check_access)
      scope = record.occurrences.where(check_id: Check.where(rule_id: record.rule_id, target_id: record.target_id))
      scope = scope.where(id: ...before) if before
      rows = scope.order(id: :desc).limit(LIMIT + 1).to_a
      evidence = rows.map { |row| ReadQueries.mask(row.evidence) }
      events = rows.take(LIMIT).each_with_index.map do |row, index|
        previous = evidence[index + 1]
        { id: row.id, check_id: check_access ? row.check_id : nil, detected_at: row.detected_at,
          evidence: evidence[index], changed: previous && previous != evidence[index] }
      end
      { occurrences: events, next_before_id: rows[LIMIT] && events.last[:id] }
    end
  end
end
