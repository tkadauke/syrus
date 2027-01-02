module ScheduledTasks
  class ScheduleActions
    KEY = "schedules"
    TASK = "scheduled_task"
    TEMPLATE = "cron_template"
    TASKS = %w[edit preview pause resume run delete duplicate].freeze
    TEMPLATES = %w[editTemplate previewTemplate deleteTemplate].freeze

    def self.revision(record) = record.updated_at.utc.iso8601(6)

    def self.repositories(user)
      Syrus::Host::RepositoryRecord.accessible_to(user).merge(Syrus::Host::RepositoryRecord.writable_by(user)).active
    end

    def self.scope(user, key, repository_id: nil)
      return CronTemplate.owned_by(user) if TEMPLATES.include?(key)

      repos = repositories(user)
      repos = repos.where(id: repository_id) if repository_id
      tasks = Task.owned_by(user).alive.where(repository_id: repos.select(:id))
      case key
      when "pause" then tasks.where(state: "scheduled")
      when "resume" then tasks.where(state: %w[paused auto_paused])
      when "run" then tasks.where.not(state: "fired")
      when "edit", "duplicate", "delete" then tasks.where(system_key: nil)
      when "preview" then tasks
      else tasks.none
      end
    end

    def self.type(key) = TEMPLATES.include?(key) ? TEMPLATE : TASK

    def self.allowed?(user, key, record)
      return true if TEMPLATES.include?(key)
      return false unless Syrus::Host::RepositoryPolicy.new(user, record.repository).write?
      return true unless key == "run"

      runnable?(record)
    end

    def self.runnable?(record, now: Time.current)
      !record.fired_in_window?(record.fire_window_start(now:, manual: true))
    end

    # scope already restricts results to writable repositories. Check manual
    # windows in bounded batches before counting a task toward the picker limit.
    def self.runnable_records(records, context)
      now = Time.current
      records.select(:id, :name, :repository_id, :updated_at, :kind, :fire_at, :last_fired_at)
        .find_in_batches(cursor: %i[name id], batch_size: context.limit).lazy
        .take_while { !context.cancelled? }.flat_map { |batch| batch.select { |task| runnable?(task, now:) } }
    end

    def self.calendar_enabled?
      Syrus::Host::PluginRegistry.providers_for("calendar:event_source").include?(CalendarEventSource)
    end

    # The editor can remain open long after discovery. Recheck the source
    # under lock before applying a submitted edit or creating a copy.
    def self.with_draft(binding, key, id: nil, repository_id: nil)
      return yield unless binding

      user = Syrus::Host::Current.interactive_user
      stale = Syrus::Host::Actions::Stale
      raise stale unless binding.respond_to?(:key?) && user && user.id == binding[:account] && ScheduledTasks.enabled?
      raise stale if binding[:follow_up] && !calendar_enabled?
      return yield unless id || binding[:duplicate]

      Task.transaction do
        expected = (id || binding[:duplicate]).to_s
        record = scope(user, key, repository_id:).lock.find_by(id: expected)
        raise stale unless record && record.id.to_s == expected && revision(record) == binding[:revision] && allowed?(user, key, record)

        yield record
      end
    end

    def self.upcoming(key, record)
      if key == "preview"
        return [] unless record.active?
        return [ record.next_fire_at ].compact if record.one_shot?
      end

      schedule = Schedules::RecurringSchedule.from_expression(record.schedule_expression, timezone: record.schedule_timezone)
      cursor = Time.current
      times = []
      5.times do
        cursor = schedule.next_fire_at(from: cursor)
        break unless cursor

        times << cursor
      end
      times
    end

    def self.repository_id(context)
      context.route[%r{\A(?:/app-shell)?/repositories/(\d+)/scheduled_tasks(?:/new)?\z}, 1]
    end

    def self.target_for(context, key)
      [ *context.selection, context.focus, context.current ].compact.find { |item| item[:type] == type(key) }
    end

    def self.discover(context)
      return {} if context.cancelled?

      user = context.user
      repo = repository_id(context)
      writable = repositories(user)
      writable = writable.where(id: repo) if repo
      rows = { "newTemplate" => true }
      if writable.exists?
        rows["new"] = true
        rows["followUp"] = true if calendar_enabled?
      end
      (TASKS + TEMPLATES).each do |key|
        break if context.cancelled?

        records = scope(user, key, repository_id: repo)
        target = target_for(context, key)
        if target
          next if context.selection.include?(target) && context.selection.many?

          record = records.find_by(id: target[:id])
          next unless record && record.id.to_s == target[:id] && revision(record) == target[:revision]

          rows[key] = allowed?(user, key, record) ? true : I18n.t("scheduled_tasks.actions.already_run")
        elsif records.exists?
          blocked = key == "run" && !runnable_records(records, context).first
          rows[key] = blocked ? I18n.t("scheduled_tasks.actions.already_run") : true
        end
      end
      rows
    end

    def self.lookup(key, query, context)
      return [] if context.cancelled? || !(TASKS + TEMPLATES).include?(key)
      return [] if target_for(context, key)

      pattern = Syrus::Host::Record.sanitize_sql_like(query.strip, "!")
      records = scope(context.user, key, repository_id: repository_id(context))
        .where("LOWER(name) LIKE LOWER(?) ESCAPE '!'", "%#{pattern}%")
      records = records.preload(:repository) if TASKS.include?(key)
      records = if key == "run"
        runnable_records(records, context).first(context.limit)
      else
        records.order(:name, :id).limit(context.limit)
      end
      records.filter_map do |record|
        next if context.cancelled?

        prefix = TASKS.include?(key) ? "#{record.repository.slug} · " : ""
        { type: type(key), id: record.id.to_s, revision: revision(record), label: "##{record.id} · #{prefix}#{record.name}".truncate(256) }
      end
    end
  end
end
