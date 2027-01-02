module Monitors
  # A child choice always includes the monitor it was offered under. Rebuild
  # that choice from the same scoped relation when the operator acts.
  class ActionProvider
    KEY = "checks"
    MONITOR = %w[edit_monitor dry_run run_now disable_monitor enable_monitor compare_versions deploy new_module new_target edit_target new_template edit_template].freeze
    CHILD = %w[disable_step enable_step repeat_run download_artifact approve_version reject_version edit_module].freeze
    ALERT = %w[acknowledge investigate accept_investigation reject_investigation].freeze
    Stale = Syrus::Host::Actions::Stale

    def self.identity(monitor)
      target = monitor.target
      revision = digest(monitor.id, monitor.updated_at, monitor.current_version_id, monitor.enabled?,
        target.id, target.updated_at, target.repository_id, target.observed_revision, monitor.template_id, monitor.template&.current_version_id)
      { type: "monitor", id: monitor.id.to_s, revision: }
    end

    # Bind propagation to the same rows that supplied the editor's variables.
    def self.template_revision(template, members)
      digest(template.id, template.current_version_id, members.sort_by(&:id).map do |member|
        [ member.id, member.updated_at.iso8601(6), member.current_version_id, member.target_id, member.template_variables ]
      end)
    end

    def self.digest(*parts)
      Digest::SHA256.hexdigest(parts.map { |v| v.respond_to?(:iso8601) ? v.iso8601(6) : v }.to_json)
    end

    def self.discover(context)
      return {} unless context.user && Monitors.enabled? && !context.cancelled?

      new(context.user, context.current, context.focus, context:).commands
    end

    def self.lookup(key, query, context)
      return [] unless context.user && Monitors.enabled? && !context.cancelled?

      new(context.user, context.current, context.focus, context:).choices(key, query.strip, context.limit)
    end

    def initialize(user, current = nil, focus = nil, context: nil)
      @context = context
      @user = user
      @current = current if current&.dig(:type) == "monitor"
      @focus = focus if %w[monitor_run monitor_alert].include?(focus&.dig(:type))
    end

    def commands
      rows = { "new_monitor" => true }
      return rows if @current && !monitor
      return rows if @focus && !valid_focus?

      if monitor
        MONITOR.each { |key| rows[key] = availability(key, monitor) }
        CHILD.each do |key|
          return {} if @context&.cancelled?
          rows[key] = true if children(key, "", 1).any?
        end
        if rows["repeat_run"] && busy?(monitor)
          rows["repeat_run"] = I18n.t("monitors.actions.busy")
        end
      elsif Monitor.exists?
        MONITOR.each do |key|
          return {} if @context&.cancelled?
          next if key == "deploy" && !@user.admin?

          rows[key] = true if monitor_scope(key).exists?
        end
      end
      ALERT.each do |key|
        return {} if @context&.cancelled?
        rows[key] = true if alerts(key).exists?
      end
      rows
    end

    def choices(key, query, limit)
      return [] if @current && !monitor
      return [] if @focus && !valid_focus?
      return children(key, query, limit) if CHILD.include?(key) && monitor
      return alert_choices(key, query, limit) if ALERT.include?(key)
      return [] unless MONITOR.include?(key)
      return [] if key == "deploy" && !@user.admin?

      scope = monitor_scope(key)
      filter(scope, Monitor.arel_table[:name], query).limit(limit).map do |record|
        self.class.identity(record).merge(label: label(record))
      end
    end

    # The browser cannot supply an endpoint or a new parent for a choice.
    def resolve!(key, target)
      raise Stale unless target.is_a?(Hash) && target[:id].is_a?(String)
      parent, child = target[:id].split(":", 2)
      raise Stale unless parent.match?(/\A[1-9]\d{0,17}\z/) && monitor && monitor.id.to_s == parent

      choice = if MONITOR.include?(key) && availability(key, monitor) == true
        self.class.identity(monitor).merge(label: label(monitor))
      elsif child.present? && CHILD.include?(key)
        children(key, "", 1, child).first
      elsif child.present? && ALERT.include?(key)
        alert_choices(key, "", 1, child).first
      end
      raise Stale unless choice && choice.slice(:type, :id, :revision) == target.slice(:type, :id, :revision)
      raise Stale if key == "repeat_run" && busy?(monitor)

      choice.merge(parent: self.class.identity(monitor), monitor_id: monitor.id, target_id: monitor.target_id, template_id: monitor.template_id, child:)
    end

    def self.checked(user, payload)
      raise Stale if Syrus::Host::Current.delegated_repository_ids
      raise Stale unless payload.is_a?(Hash) && user && payload["account"] == user.id && Monitors.enabled?
      target = payload["target"]
      raise Stale unless target.is_a?(Hash) && target["id"].is_a?(String)
      id = target["id"].split(":").first
      raise Stale unless id&.match?(/\A[1-9]\d{0,17}\z/)

      record = Monitor.find(id)
      locked_target = record.target
      locked_target.with_lock do
        # Serialize edits from different members before locking individual monitors.
        template = Template.lock.find(record.template_id) if payload["key"] == "edit_template"
        record.lock!
        raise Stale if template && record.template_id != template.id
        raise Stale unless record.target_id == locked_target.id

        lock_subject!(record, payload["key"], target["id"].split(":", 2).last)
        provider = new(user.reload(lock: true), identity(record))
        yield provider.resolve!(payload["key"], target.symbolize_keys)
      end
    rescue ActiveRecord::RecordNotFound
      raise Stale
    end

    # Some subjects can change without changing the monitor itself. Lock
    # those rows before rebuilding the eligibility and revision evidence.
    def self.lock_subject!(record, key, child)
      return unless child&.match?(/\A[1-9]\d{0,17}\z/)

      if ALERT.include?(key)
        failure = record.failures.lock.find(child)
        failure.investigation&.lock!
      end
      if key == "edit_module"
        names = record.current_version&.module_references&.pluck("name")
        SharedModule.where(name: names).lock.find(child)
      end
      record.runs.history.lock.find(child) if key == "repeat_run"
    end

    private

    def monitor
      return unless @current
      return @monitor if defined?(@monitor)

      record = Monitor.includes(:target, :current_version).find_by(id: @current[:id])
      @monitor = record if record && self.class.identity(record) == @current
    end

    def valid_focus?
      return false unless monitor
      return false unless @focus[:id].start_with?("#{monitor.id}:")

      id = @focus[:id].split(":").last
      if @focus[:type] == "monitor_run"
        run = monitor.runs.history.find_by(id:)
        run && run_choice(run).slice(:type, :id, :revision) == @focus
      else
        failure = monitor.failures.find_by(id:)
        failure && self.class.alert_choice(failure).slice(:type, :id, :revision) == @focus
      end
    end

    def label(record)
      "#{record.name} · #{record.target.name} · ##{record.id}".truncate(250)
    end

    def monitor_scope(key)
      scope = Monitor.includes(:target, :template).order(:name, :id)
      scope = scope.where(id: monitor.id) if monitor
      scope = scope.where.not(template_id: nil) if key == "edit_template"
      scope = scope.where.not(current_version_id: nil) unless %w[edit_monitor new_module new_target edit_target new_template edit_template deploy].include?(key)
      scope = scope.where.not(id: Run.in_flight.select(:monitor_id).where.not(monitor_id: nil)) if key == "run_now"
      if %w[enable_monitor disable_monitor run_now].include?(key)
        disabled = Monitor.where(enabled: false).where("disabled_until IS NULL OR disabled_until > ?", Time.current)
        scope = key == "enable_monitor" ? scope.where(id: disabled.select(:id)) : scope.where.not(id: disabled.select(:id))
      end
      scope = scope.where(id: MonitorVersion.group(:monitor_id).having("COUNT(*) >= 2").select(:monitor_id)) if key == "compare_versions"
      scope
    end

    def availability(key, record)
      return @user.admin? if key == "deploy"
      return record.template_id.present? if key == "edit_template"
      return !record.enabled? if key == "enable_monitor"
      return true if %w[edit_monitor new_module new_target edit_target new_template].include?(key)
      return false unless record.current_version_id
      return record.enabled? if key == "disable_monitor"
      return record.versions.offset(1).exists? if key == "compare_versions"
      return true unless key == "run_now"
      return false unless record.enabled?

      busy?(record) ? I18n.t("monitors.actions.busy") : true
    end

    def busy?(record) = record.runs.in_flight.exists?

    def filter(scope, column, query)
      return scope if query.empty?

      scope.where(column.lower.matches("%#{Monitor.sanitize_sql_like(query.downcase, "!")}%", "!"))
    end

    def children(key, query, limit, id = nil)
      return [] unless monitor.current_version
      return steps(key, query, limit, id) if %w[disable_step enable_step].include?(key)
      return modules(query, limit, id) if key == "edit_module"
      return artifacts(query, limit, id) if key == "download_artifact"

      if key == "repeat_run"
        scope = monitor.runs.history.terminal.joins(:monitor_version)
          .where(monitors_monitor_versions: { approval_state: %w[approved not_required], monitor_id: monitor.id })
        scope = scope.where(id: @focus[:id].split(":").last) if @focus&.dig(:type) == "monitor_run"
        return numbered(scope, :id, query, id).includes(:monitor_version).limit(limit).map { |run| run_choice(run) }
      end
      scope = monitor.versions.pending
      approving = key == "approve_version"
      scope = scope.where(base_version_id: monitor.current_version_id) if approving
      candidates = numbered(scope, :number, query, id)
      # Expiry lives in the change summary. Filter before limiting so an
      # expired proposal cannot hide an older eligible version.
      versions = []
      batch_size = [ limit, 20 ].max
      while versions.size < limit
        return [] if @context&.cancelled?

        batch = candidates.limit(batch_size).to_a
        versions.concat(batch.reject { |version| approving && version.disable_expired? })
        break if batch.size < batch_size

        candidates = candidates.where(number: ...batch.last.number)
      end
      versions.first(limit).map do |version|
        child_choice("version", version.number, "v#{version.number}", version.id, version.updated_at)
      end
    end

    def numbered(scope, column, query, id)
      scope = scope.where(column => id) if id
      if query.present?
        number = query.delete_prefix("#").delete_prefix("v")
        return scope.none unless number.match?(/\A[1-9]\d{0,17}\z/)

        scope = scope.where(column => number)
      end
      scope.order(column => :desc)
    end

    def child_choice(type, id, text, *parts)
      self.class.child_choice(monitor, type, id, text, *parts)
    end

    def self.child_choice(record, type, id, text, *parts)
      { type: "monitor_#{type}", id: "#{record.id}:#{id}",
        revision: digest(identity(record)[:revision], type, id, *parts),
        label: "#{text} · #{record.name} · #{record.target.name}".truncate(256) }
    end

    def self.run_choice(run)
      child_choice(run.monitor, "run", run.id, "##{run.id} · v#{run.monitor_version&.number}", run.state, run.updated_at)
    end

    def run_choice(run) = self.class.run_choice(run)

    def steps(key, query, limit, id)
      version = monitor.current_version
      (version.steps + version.teardown_steps).filter_map do |step|
        next if id && id != step["id"]
        next unless step["id"].include?(query.downcase) && StepState.enabled?(step) == (key == "disable_step")

        child_choice("step", step["id"], step["id"], version.id)
      end.first(limit)
    end

    def modules(query, limit, id)
      names = monitor.current_version.module_references.pluck("name")
      scope = SharedModule.where(name: names)
      scope = scope.where(id:) if id
      filter(scope, SharedModule.arel_table[:name], query).order(:name).limit(limit).map do |shared|
        child_choice("module", shared.id, shared.name, shared.current_version_id)
      end
    end

    def artifacts(query, limit, id)
      runs = monitor.runs.history
      runs = runs.where(id: @focus[:id].split(":").last) if @focus&.dig(:type) == "monitor_run"
      scope = Artifact.joins(:step_result).where(monitors_step_results: { run_id: runs.select(:id) })
      scope = scope.where(id:) if id
      filter(scope, Artifact.arel_table[:kind], query).order(id: :desc).limit(limit)
        .pluck(:id, :kind, "monitors_step_results.run_id", "monitors_step_results.step_id").map do |artifact, kind, run, step|
          child_choice("artifact", artifact, "#{kind} ##{artifact} · #{step} · ##{run}", run).merge(run_id: run)
        end
    end

    def alerts(key)
      scope = Failure.all
      scope = scope.where(monitor_id: monitor.id) if monitor
      scope = scope.where(id: @focus[:id].split(":").last) if @focus&.dig(:type) == "monitor_alert"
      return scope.opened.where(acknowledged_at: nil) if key == "acknowledge"

      writable = Syrus::Host::Repositories.writable_by(@user).select(:id)
      scope = scope.where(monitor_id: Monitor.where(target_id: Target.where(repository_id: writable).select(:id)).select(:id))
      return scope.opened.where.missing(:investigation) if key == "investigate"

      scope.joins(:investigation).merge(Investigation.where(state: "reported", decision: "pending").where.not(proposal: nil))
    end

    def self.alert_choice(failure)
      investigation = failure.investigation
      text = [ "##{failure.id}", failure.step_id, failure.outcome_code, investigation&.proposal_kind ].compact.join(" · ")
      child_choice(failure.monitor, "alert", failure.id, text,
        failure.updated_at, investigation&.id, investigation&.updated_at)
    end

    def alert_choices(key, query, limit, id = nil)
      scope = alerts(key)
      scope = scope.where(id:) if id
      scope = scope.where(id: query.delete_prefix("#")) if query.match?(/\A#?\d+\z/)
      scope = filter(scope, Failure.arel_table[:step_id], query) unless query.match?(/\A#?\d+\z/)
      scope.includes(:investigation, monitor: [ :target, :template ]).order(id: :desc).limit(limit).map { |failure| self.class.alert_choice(failure) }
    end
  end
end
