module ScheduledTasks
  # The pages this plugin owns. They were entries in core's React route table
  # and in config/routes.rb; both named components core no longer ships.
  class SidebarPages
    include Syrus::Host::SidebarPage

    COMPONENT = "scheduled_tasks/ScheduledTasksPage".freeze

    def self.task_path(id) = "/scheduled_tasks/#{id}"
    def self.template_path(id) = "/cron_templates/#{id}"

    def self.sidebar_pages
      [
        {
          id: "scheduled_tasks.index",
          label: "Schedules",
          label_key: "nav:schedules",
          path: "/scheduled_tasks",
          paths: [
            "/scheduled_tasks",
            "/scheduled_tasks/new",
            task_path(":id"),
            "/scheduled_tasks/:id/edit",
            "/repositories/:repository_id/scheduled_tasks",
            "/repositories/:repository_id/scheduled_tasks/new"
          ],
          component: COMPONENT,
          icon: "schedule",
          section: "primary",
          order: 30
        },
        {
          id: "scheduled_tasks.cron_templates",
          label: "Schedule templates",
          path: "/cron_templates",
          paths: [
            "/cron_templates",
            "/cron_templates/new",
            template_path(":id"),
            "/cron_templates/:id/edit"
          ],
          component: COMPONENT,
          section: "settings",
          order: 101
        }
      ]
    end
  end
end
