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
      @revisions = {
        target: ->(target) { [ target.cache_key_with_version ] },
        rule: ->(rule) { [ rule.cache_key_with_version, rule.active_version_id, rule.versions.maximum(:number), rule.target.cache_key_with_version ] },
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
        if %i[target rule].include?(kind)
          match = match.or(table[:name].lower.matches("%#{Target.sanitize_sql_like(term.downcase, "!")}%", "!"))
        end
        records = records.where(match)
      end
      rows = []
      records.order(id: :desc).limit(context.limit).each do |record|
        break if context.cancelled?
        next unless status(key, record) == true

        label = %i[target rule].include?(kind) ? "#{record.name} · ##{record.id}" : "##{record.id}"
        rows << identity(kind, record).merge(label: label)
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
      candidates(key).order(id: :desc).limit(context.limit).each do |candidate|
        break if context.cancelled?
        result = status(key, candidate)
        return true if result == true
        reason ||= result
      end
      reason
    end

    def status(key, record)
      if key == "job_policy"
        repo = record.job_settings&.dig("repository_id")
        return if repo && !Syrus::Host::Repositories.writable_by(@user).exists?(id: repo)
      end
      if key == "file_job"
        return true if JobFiling.new(record.rule, @access.context).preview(record.id)
        return
      end
      if key == "recheck"
        return blocked(:inactive) unless record.rule.enabled?
        return unless ViolationHistory.new(@access).recheck_version(record)
        return blocked(:pack) unless record.rule.active_version.pack_available?
      end
      @access.actions.authorize_schedule!(record.target) if key == "schedule"
      if %w[run disable].include?(key)
        return blocked(:inactive) unless record.enabled? && record.active_version_id
        return blocked(:pack) if key == "run" && !record.active_version&.pack_available?
      end
      if %w[test publish activate].include?(key)
        version = record.current_version
        return blocked(:version) unless version
        return blocked(:version) if key == "publish" && version.evaluation["identity_columns"].blank?
        return blocked(:connection) if key != "publish" && record.connection_changed?
        return blocked(:pack) if key == "activate" && !version.pack_available?
        return if key == "activate" && !record.active_version_id && !@access.actions.allowed?(:cursor, target: record.target)
      end
      if %w[create_rule preview test publish activate run].include?(key)
        target = COMMANDS.fetch(key).first == :target ? record : record.target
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
