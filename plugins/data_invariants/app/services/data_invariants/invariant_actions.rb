module DataInvariants
  class InvariantActions
    KEY = "invariants"
    # Only app resources have identities here. Pack releases and historical
    # versions never stand in for the current editable rule.
    COMMANDS = {
      "update_target" => [ :target, :connections ],
      "create_rule" => [ :target, :edit, :test ],
      "preview" => [ :target, :test ],
      "test" => [ :rule, :test ],
      "publish" => [ :rule, :edit, :test ],
      "activate" => [ :rule, :activate, :test ],
      "disable" => [ :rule, :activate ],
      "run" => [ :rule, :run ],
      "cancel_check" => [ :check ],
      "recheck" => [ :violation, :run ],
      "disposition" => [ :violation, :acknowledge ],
      "file_job" => [ :violation, :file_job ],
      "job_policy" => [ :rule, :manage_job_policy ],
      "schedule" => [ :rule, :edit, :activate ]
    }.freeze

    def self.access_version(user)
      [ ViewGrant, ActionGrant ].map { |model| model.where(user_id: user.id).cache_key_with_version }.join("/")
    end

    def self.discover(context) = new(AppAccess.new(context.user)).discover(context)
    def self.lookup(key, query, context) = new(AppAccess.new(context.user)).lookup(key, query, context)

    def initialize(access)
      @access = access
      @user = access.context.user
      @views = access.views
      @relations = {}
      @latest = {}
      @active = {}
      @target_access = {}
      @history = ViolationHistory.new(access)
      @revisions = {
        target: ->(target) { [ target.cache_key_with_version ] },
        rule: ->(rule) { [ rule.cache_key_with_version, rule.active_version_id, latest(rule)&.number, rule.target.cache_key_with_version ] },
        violation: ->(episode) { [ episode.cache_key_with_version, episode.rule.cache_key_with_version, episode.rule.active_version_id ] },
        # Progress updates don't change the running attempt being cancelled.
        check: ->(check) { [ check.id, check.state, check.started_at&.iso8601(6) ] }
      }
      @scopes = { target: -> { access.targets }, rule: -> { @views.rules },
        check: -> { @views.checks.where(state: "running", finished_at: nil) }, violation: -> { @views.violations } }
    end

    def identity(kind, record)
      parts = @revisions.fetch(kind).call(record)
      { type: "invariant_#{kind}", id: record.id.to_s, revision: Digest::SHA256.hexdigest(parts.join("/")) }
    end

    def discover(context)
      return {} unless DataInvariants.enabled? && @access.available?

      rows = {}
      rows["create_target"] = true if @user.admin?
      COMMANDS.each do |key, (kind, *)|
        break if context.cancelled?
        current = context.current
        if current && current[:type] == "invariant_#{kind}"
          next unless valid_id?(current[:id])
          record = scope(key).find_by(id: current[:id])
          next unless record && current == identity(kind, record)
          rows[key] = status(key, record)
        else
          rows[key] = availability(key, context)
        end
      end
      rows.compact
    end

    def lookup(key, query, context)
      return [] unless COMMANDS.key?(key) && DataInvariants.enabled?
      kind = COMMANDS.fetch(key).first
      records = candidates(key)
      table = records.klass.arel_table
      term = query.strip
      unless term.empty?
        number = term.delete_prefix("#")
        match = table[:id].eq(valid_id?(number) ? number.to_i : -1)
        if %i[target rule].include?(kind) && !term.match?(/\A#[1-9]\d*\z/)
          match = match.or(table[:name].lower.matches("%#{Target.sanitize_sql_like(term.downcase, "!")}%", "!"))
        end
        records = records.where(match)
      end
      rows = []
      each_candidate(key, records, context) do |record, result|
        next unless result == true

        label = %i[target rule].include?(kind) ? "#{record.name} · ##{record.id}" : "##{record.id}"
        rows << identity(kind, record).merge(label: label)
        break if rows.size >= context.limit
      end
      rows
    end

    def resolve!(key, id, revision, lock: false)
      raise ActiveRecord::RecordNotFound unless DataInvariants.enabled? && COMMANDS.key?(key)
      record = scope(key).lock(lock).find(id)
      raise ActiveRecord::RecordNotFound unless identity(COMMANDS.fetch(key).first, record)[:revision] == revision &&
        status(key, record) == true

      record
    end

    private

    def valid_id?(value) = /\A[1-9]\d{0,18}\z/.match?(value) && value.to_i < 2**63

    def scope(key)
      kind, *actions = COMMANDS.fetch(key)
      records = @relations[kind] ||= @scopes.fetch(kind).call
      return records.none if kind == :check && !@user.admin?
      unless @user.admin?
        actions.each do |action|
          grants = ActionGrant.where(user_id: @user.id, action: action).select(:target_id)
          records = records.where((kind == :target ? :id : :target_id) => grants)
        end
      end
      return records.where(rule_id: @views.rules, resolved_at: nil) if key == "file_job"
      return records.where(resolved_at: nil, disposition: nil) if key == "disposition"

      records
    end

    def candidates(key)
      records = scope(key)
      return records.where(enabled: true).where.not(active_version_id: nil) if %w[run disable].include?(key)
      return records.where(id: RuleVersion.select(:rule_id)) if %w[test activate publish].include?(key)
      if %w[file_job recheck].include?(key)
        rules = Rule.where(enabled: true)
        rules = rules.where.not(job_mode: "disabled") if key == "file_job"
        return records.where(rule_id: rules.select(:id))
      end
      records
    end

    def availability(key, context)
      return scope(key).exists? || nil if %w[update_target cancel_check disposition].include?(key)

      reason = nil
      each_candidate(key, candidates(key), context) do |_, result|
        return true if result == true
        reason ||= result
      end
      reason
    end

    # Page by primary key until enough eligible choices have been found.
    # Encrypted version settings cannot be filtered by the database.
    def each_candidate(key, records, context)
      kind = COMMANDS.fetch(key).first
      records = records.preload(:target) if kind == :rule
      records = records.preload(rule: :target) if kind == :violation
      records.find_in_batches(batch_size: context.limit, order: :desc) do |batch|
        return if context.cancelled?

        preload_versions(batch, key) if kind == :rule
        preload_active(batch.map(&:rule)) if key == "recheck"
        eligible = filing_ids(batch, context) if key == "file_job"
        eligible = editable_policy_ids(batch) if key == "job_policy"
        batch.each do |record|
          return if context.cancelled?

          yield record, eligible ? eligible.include?(record.id) : status(key, record)
        end
      end
    end

    def preload_versions(rules, key)
      ids = rules.map(&:id) - @latest.keys
      if ids.any?
        numbers = RuleVersion.where(rule_id: ids).group(:rule_id).maximum(:number)
        @latest.merge!(ids.index_with(nil))
        if numbers.any?
          versions = RuleVersion.where([ :rule_id, :number ] => numbers.to_a).select(:id, :rule_id, :number, :evaluation)
          @latest.merge!(versions.index_by(&:rule_id))
        end
      end
      preload_active(rules) if key == "run"
    end

    def preload_active(rules)
      ids = rules.filter_map(&:active_version_id).uniq
      @active = RuleVersion.where(id: ids).select(:id, :rule_id, :evaluation).index_by(&:id)
    end

    def latest(rule)
      @latest.fetch(rule.id) { @latest[rule.id] = rule.current_version }
    end

    def active(rule)
      version = @active.fetch(rule.active_version_id) { rule.active_version }
      version if version&.rule_id == rule.id
    end

    def editable_policy_ids(rules)
      repos = rules.to_h { |rule| [ rule.id, rule.job_settings&.dig("repository_id") ] }
      writable = Syrus::Host::Repositories.writable_by(@user).where(id: repos.values.compact).pluck(:id).to_set
      repos.filter_map { |id, repo| id if !repo || writable.include?(repo) }.to_set
    end

    def filing_ids(batch, context)
      ids = Set.new
      batch.group_by(&:rule).each do |rule, episodes|
        break if context.cancelled?

        scope = JobFiling.new(rule, @access.context).reviewable_episodes
        ids.merge(scope.where(id: episodes.map(&:id)).pluck(:id))
      end
      ids
    end

    def status(key, record)
      if key == "job_policy"
        return true if editable_policy_ids([ record ]).include?(record.id)
        return
      end
      if key == "file_job"
        return true if JobFiling.new(record.rule, @access.context).reviewable_episodes.exists?(id: record.id)
        return
      end
      if key == "recheck"
        return blocked(:inactive) unless record.rule.enabled?
        version = active(record.rule)
        return unless @history.recheck_version(record, version:)
        return blocked(:pack) unless version.pack_available?
      end
      return target_status(key, record.target) if key == "schedule"
      if %w[run disable].include?(key)
        return blocked(:inactive) unless record.enabled? && record.active_version_id
        return blocked(:pack) if key == "run" && !active(record)&.pack_available?
      end
      if %w[test publish activate].include?(key)
        version = latest(record)
        return blocked(:version) unless version
        return blocked(:version) if key == "publish" && version.evaluation["identity_columns"].blank?
        return blocked(:connection) if key != "publish" && record.connection_changed?
        return blocked(:pack) if key == "activate" && !version.pack_available?
        return if key == "activate" && !record.active_version_id && !target_status(:cursor, record.target)
      end
      if %w[create_rule preview test publish activate run].include?(key)
        target = COMMANDS.fetch(key).first == :target ? record : record.target
        return target_status(key, target)
      end
      true
    end

    def target_status(key, target)
      cache_key = [ key, target.id ]
      return @target_access[cache_key] if @target_access.key?(cache_key)

      @target_access[cache_key] = check_target(key, target)
    end

    def check_target(key, target)
      return @access.actions.allowed?(:cursor, target:) if key == :cursor

      if key == "schedule"
        @access.actions.authorize_schedule!(target)
      else
        return blocked(:connection) unless target.credential_available?
        @access.actions.authorize_credential!(target)
        target.database(context: @access.context).authorize_execution!(@access.context) if key == "run"
      end
      true
    rescue ActiveRecord::RecordNotFound, Database::Rejected
      nil
    end

    def blocked(reason) = I18n.t("data_invariants.actions.#{reason}")
  end
end
