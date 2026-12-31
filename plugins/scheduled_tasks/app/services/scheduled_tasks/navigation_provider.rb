module ScheduledTasks
  class NavigationProvider
    MATCH_KINDS = %w[exact prefix fuzzy].freeze

    def self.navigation
      { key:, owns: [ "entity:#{entity}" ], routes: [ path(":id") ], minQueryLength: 1 }
    end

    def self.search(query, context)
      term = query.strip
      return [] if term.empty? || context.cancelled?

      pattern = Syrus::Host::Record.sanitize_sql_like(term, "!")
      # Fold both operands in SQL because SQLite's LOWER handles only ASCII.
      rank = Arel.sql("CASE WHEN LOWER(name) = LOWER(?) THEN 0 WHEN LOWER(name) LIKE LOWER(?) ESCAPE '!' THEN 1 ELSE 2 END AS match_rank",
        term, "#{pattern}%")
      visible(context).where("LOWER(name) LIKE LOWER(?) ESCAPE '!'", "%#{pattern}%")
        .select(:id, rank).order(:match_rank, :name, :id).limit(context.limit).map do |record|
          { id: Syrus::Host::Navigation.entity(entity, record.id), matchKind: MATCH_KINDS.fetch(record.match_rank) }
        end
    end

    def self.resolve(ids, context)
      prefix = "entity:#{entity}:"
      numbers = ids.first(context.limit).filter_map { |id| id[/\A#{Regexp.escape(prefix)}([1-9]\d{0,18})\z/, 1] }
      return [] if numbers.empty? || context.cancelled?

      records(context).where(id: numbers).map do |record|
        { id: Syrus::Host::Navigation.entity(entity, record.id), title: record.name,
          category: "all", url: path(record.id), icon: "schedule",
          subtitle: I18n.t("scheduled_tasks.navigation.#{key}.type") }.merge(metadata(record))
      end
    end

    class Tasks < NavigationProvider
      def self.key = "tasks"
      def self.entity = "scheduled_tasks.task"
      def self.path(id) = SidebarPages.task_path(id)
      def self.visible(context) = Task.owned_by(context.user).alive.where(repository_id: context.repository_ids)
      def self.records(context) = visible(context).select(:id, :name, :repository_id).preload(:repository)

      def self.metadata(task)
        slug = task.repository.slug
        { repository: slug, repositoryId: task.repository_id,
          breadcrumbs: [ I18n.t("scheduled_tasks.navigation.tasks.parent"), slug ] }
      end
    end

    class Templates < NavigationProvider
      def self.key = "templates"
      def self.entity = "scheduled_tasks.cron_template"
      def self.path(id) = SidebarPages.template_path(id)
      def self.visible(context) = CronTemplate.owned_by(context.user)
      def self.records(context) = visible(context).select(:id, :name)

      def self.metadata(_template)
        { breadcrumbs: [ I18n.t("scheduled_tasks.navigation.templates.parent") ] }
      end
    end
  end
end
