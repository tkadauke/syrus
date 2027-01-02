module Coworkers
  class Actions
    KEY = "controls"
    TYPE = "coworkers.coworker"
    CLEANUP = { "retry_provisioning_cleanup" => "cleanup_pending", "acknowledge_provisioning_cleanup" => "manual_attention" }.freeze
    SCHEDULES = { "pause_schedule" => %w[scheduled], "resume_schedule" => %w[paused auto_paused],
      "update_schedule" => %w[scheduled paused auto_paused], "fire_schedule" => %w[scheduled paused auto_paused] }.freeze
    CHAT = %w[add_to_chat remove_from_chat update_chat_agent].freeze
    REQUEST = %w[approve reject].freeze
    PROFILE = %w[update destroy restore update_grant disable_autonomy environment_action create_chat create_schedule test_remote].freeze
    KEYS = PROFILE + CHAT + REQUEST + SCHEDULES.keys + CLEANUP.keys + %w[retry_workspace_save]

    def self.revision(*records)
      Digest::SHA256.hexdigest(records.map { |record| [ record.id, record.updated_at&.iso8601(6), record.try(:state), record.try(:handle) ] }.to_json)
    end

    def self.access_version(user)
      rules = Syrus::Host::PermissionRules.where(owner_user: user, subject_selector_type: "agent").active
      [ rules.count, rules.maximum(:updated_at)&.iso8601(6), rules.maximum(:id) ].join(":")
    end

    def self.discover(context)
      catalog = for_context(context)
      return {} unless catalog

      rows = {}
      rows["create"] = true if CoworkerPolicy.new(context.user, Coworker.new(owner_user: context.user)).create?
      KEYS.each do |key|
        break if context.cancelled?
        row = catalog.choices(key, "", 1).first
        rows[key] = row[:disabled] || true if row
      end
      rows
    end

    def self.lookup(key, query, context)
      return [] if context.cancelled?

      for_context(context)&.choices(key, query, context.limit) || []
    end

    def self.for_context(context)
      match = %r{\A(?:/app-shell)?/coworkers(?:/([1-9]\d*))?/?\z}.match(context.route)
      return unless match && Coworkers.enabled?
      return new(context.user) unless match[1] || context.current

      current = context.current
      return unless current && current[:type] == TYPE && current[:id] == match[1]

      catalog = new(context.user, match[1])
      record = catalog.scope.first
      catalog if record && revision(record) == current[:revision]
    end

    attr_reader :scope

    def initialize(user, id = nil)
      @user = user
      @id = id
      @scope = CoworkerPolicy::Scope.new(user, Coworker.all).resolve
      @scope = scope.where(id:) if id
    end

    # Execution always constrains both halves of a pair before applying the limit.
    def choices(key, query, limit, child: nil, lock: false)
      return [] unless KEYS.include?(key)
      return [] if key.end_with?("schedule") && !(defined?(ScheduledTasks) && ScheduledTasks.enabled?)

      @child, @lock, @limit = child, lock, limit
      @term = query.strip.delete_prefix("@").downcase
      return cleanup(key) if CLEANUP.key?(key)
      return schedules(key) if SCHEDULES.key?(key)
      return chats(key) if CHAT.include?(key)
      return requests if REQUEST.include?(key)
      return saves if key == "retry_workspace_save"

      profiles(key)
    end

    private

    attr_reader :user

    def active = scope.where(state: "active")
    def live = scope.where(state: %w[active paused])

    def matching(relation, *fields)
      return relation if @term.blank?

      pattern = "%#{Coworker.sanitize_sql_like(@term, "!")}%"
      relation.where(fields.map { |field| field.lower.matches(pattern, "!") }.reduce(:or))
    end

    def records(relation)
      relation = relation.where(id: @child) if @child
      relation.lock(@lock).reorder(:id).limit(@limit)
    end

    def identity(record, *extra)
      { type: TYPE, id: record.id.to_s, revision: Actions.revision(record, *extra),
        label: "@#{record.handle} · #{record.name}".truncate(256) }
    end

    def pair(coworker, item, kind, label, *extra)
      { type: "coworkers.#{kind}", id: "#{coworker.id}:#{item.id}", revision: Actions.revision(coworker, item, *extra),
        label: "@#{coworker.handle} · ##{item.id} #{label}".truncate(256) }
    end

    def profiles(key)
      relation = live
      relation = scope.where(state: "archived") if key == "restore"
      relation = active if %w[create_chat create_schedule environment_action].include?(key)
      if key == "environment_action"
        return [] unless user.admin?
        relation = relation.joins(:environment)
      end
      table = Coworker.arel_table
      relation = matching(relation, table[:name], table[:handle])
      relation = with_workspace(relation) if %w[create_schedule create_chat].include?(key)
      if key == "disable_autonomy"
        grants = Syrus::Host::PermissionRules.where(owner_user: user, subject_selector_type: "agent", policy: "allow").active
        families = JobAutonomy::CAPABILITIES.values.uniq
        predicate = families.map { "capability LIKE ?" }.join(" OR ")
        eligible = grants.where(capability: families).or(grants.where(predicate, *families.map { |name| "#{name}@v%" }))
        relation = relation.where(id: eligible.select(:subject_selector_id))
      end
      candidates = relation.order(:id).lock(@lock).limit(@limit)
      candidates.filter_map do |record|
        if key == "disable_autonomy"
          grants = AutonomyKillSwitch.rules(record)
          next if grants.empty?
          next identity(record, *grants.sort_by(&:id))
        end
        row = identity(record)
        if key == "destroy" && @id && record.chats.where(turn_in_flight: true).exists?
          row[:disabled] = I18n.t("api.coworkers.action_busy")
        end
        row
      end
    end

    # Match the owner's configured SSH or HTTPS remote before limiting results.
    # Arel renders concatenation for both SQLite and MySQL.
    def with_workspace(relation, repository_id: nil)
      repo = Syrus::Host::Repositories.arel_table
      slug = repo[:owner].concat(Arel::Nodes.build_quoted("/")).concat(repo[:name])
      remote = Coworker.arel_table[:workspace_repo].lower
      urls = [ "https://github.com/", "git@github.com:" ].flat_map do |prefix|
        url = Arel::Nodes::Concat.new(Arel::Nodes.build_quoted(prefix), slug)
        [ url, Arel::Nodes::Concat.new(url, Arel::Nodes.build_quoted(".git")) ]
      end
      repos = Syrus::Host::Repositories.writable_by(user).active
      repos = repos.where(repo[:id].eq(repository_id)) if repository_id
      relation.where(repos.where(urls.map { |url| remote.eq(Arel::Nodes::NamedFunction.new("LOWER", [ url ])) }.reduce(:or)).arel.exists)
    end

    def cleanup(key)
      return [] if @id
      visible = ProvisioningAttempt.unresolved.where(owner_user: user).order(updated_at: :desc).limit(25).ids
      attempts = ProvisioningAttempt.unresolved.where(owner_user: user, id: visible, state: CLEANUP.fetch(key))
      records(matching(attempts, ProvisioningAttempt.arel_table[:handle])).map do |attempt|
        { type: "coworkers.cleanup", id: attempt.id.to_s, revision: Actions.revision(attempt), label: "@#{attempt.handle} · ##{attempt.id}" }
      end
    end

    def schedules(key)
      owners = %w[fire_schedule resume_schedule].include?(key) ? active : live
      tasks = ScheduledTasks::Task.alive.where(coworker_id: owners.select(:id), user_id: user.id,
        state: SCHEDULES.fetch(key))
      tasks = with_workspace(tasks, repository_id: ScheduledTasks::Task.arel_table[:repository_id])
      nested(tasks, ScheduledTasks::Task.arel_table[:name]) { |c, task| pair(c, task, "schedule", task.name) }
    end

    def saves
      links = Chat.where(coworker_id: live.select(:id), chat_session_id: user.chat_sessions.active.select(:id))
        .where.not(unsaved_workspace_branch: [ nil, "" ])
      nested(links, Chat.arel_table[:unsaved_workspace_branch]) { |c, link| pair(c, link, "save", link.unsaved_workspace_branch) }
    end

    def nested(relation, field)
      table = Coworker.arel_table
      rows = relation.joins("INNER JOIN coworkers ON coworkers.id = #{relation.table_name}.coworker_id")
      items = records(matching(rows, field, table[:name], table[:handle])).to_a
      parents = scope.where(id: items.map(&:coworker_id)).index_by(&:id)
      items.map { |item| yield parents.fetch(item.coworker_id), item }
    end

    def requests
      actions = PendingApprovals.new(owner: user).relation.where(non_actionable_at: nil)
        .joins("INNER JOIN coworker_chats ON coworker_chats.chat_session_id = chat_pending_actions.chat_session_id")
        .joins("INNER JOIN coworkers ON coworkers.id = coworker_chats.coworker_id")
        .where(coworkers: { id: active.select(:id) })
      table = Coworker.arel_table
      actions = actions.where(chat_pending_actions: { id: @term }) if @term.match?(/\A\d+\z/)
      actions = matching(actions, table[:name], table[:handle]) unless @term.match?(/\A\d+\z/)
      items = records(actions.select("chat_pending_actions.*, coworkers.id AS parent_id")).to_a
      parents = active.where(id: items.map(&:parent_id)).index_by(&:id)
      items.map { |item| pair(parents.fetch(item.parent_id), item, "request", item.payload["tool_name"]) }
    end

    def chats(key)
      owners = key == "remove_from_chat" ? live : active
      sessions = user.chat_sessions.active.ordinary_chats.where.not(id: Chat.select(:chat_session_id))
      sessions = sessions.joins("CROSS JOIN coworkers LEFT JOIN coworkers_chat_agents agents ON agents.coworker_id = coworkers.id AND agents.chat_session_id = chat_sessions.id")
        .where(coworkers: { id: owners.select(:id) })
      sessions = key == "add_to_chat" ? sessions.where("agents.id IS NULL") : sessions.where("agents.id IS NOT NULL")
      table = Coworker.arel_table
      rows = matching(sessions, sessions.klass.arel_table[:title], table[:handle], table[:name])
      items = records(rows.select("chat_sessions.*, coworkers.id AS parent_id, agents.id AS agent_id")).order("coworkers.id").to_a
      parents = owners.where(id: items.map(&:parent_id)).index_by(&:id)
      agents = ChatAgent.where(id: items.map(&:agent_id)).index_by(&:id)
      items.map do |item|
        agent = agents[item.agent_id]
        row = pair(parents.fetch(item.parent_id), item, "chat", item.title, *Array(agent))
        if key == "update_chat_agent"
          row[:after_reply] = agent.after_reply == "wake" ? "quiet" : "wake"
          row[:label] = "#{row[:label].truncate(180)} → #{I18n.t("api.coworkers.reply_#{row[:after_reply]}")}"
        end
        row
      end
    end
  end
end
