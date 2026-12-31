module ScheduledTasks
  # A reusable prompt + schedule an operator can apply to several Tasks.
  # Applying copies the values; later template edits do not rewrite the Tasks
  # that already used it.
  class CronTemplate < Syrus::Host::Record
    self.table_name = "scheduled_task_cron_templates"
    PR_PILEUP_POLICIES = %w[ skip pile replace ].freeze

    attribute :schedule_timezone, :string, default: -> { Schedules::RecurringSchedule.server_timezone }

    DEFAULT_TEMPLATES = [
      {
        name: "Deduplicate code",
        description: "Finds and consolidates duplicated logic.",
        prompt: <<~PROMPT.strip,
          Survey {{repo_slug}} for duplicated logic — repeated helper methods,
          copy-pasted service objects, near-identical components, or parallel
          implementations of the same behavior. When you find a safe,
          well-scoped duplication to consolidate, extract a shared abstraction
          and update every call site, with tests covering the consolidated
          code path. Keep the change narrowly scoped to one duplication per
          run; don't restructure unrelated code.

          If nothing meets the bar, call submit_summary with a one-line note
          and finish without committing — that's a normal, successful outcome.
        PROMPT
        cron_expression: "0 9 * * 1",
        pr_pileup_policy: "skip"
      },
      {
        name: "Keep documentation up to date",
        description: "Audits docs against recent code changes.",
        prompt: <<~PROMPT.strip,
          Compare recent commits on {{repo_slug}} against its documentation
          (README, top-level agent/contributor guide, and any docs directory)
          to find operator-facing or contributor-facing behavior that has
          drifted out of sync with what's documented. Fix the stale or
          missing documentation for one concrete drift at a time — don't
          rewrite unrelated sections.

          If everything is already current, call submit_summary with a
          one-line note and finish without committing — that's a normal,
          successful outcome.
        PROMPT
        cron_expression: "0 9 * * 3",
        pr_pileup_policy: "skip"
      },
      {
        name: "Increase test coverage",
        description: "Adds tests for under-covered, high-risk code.",
        prompt: <<~PROMPT.strip,
          Find under-tested files in {{repo_slug}} and add focused tests for
          the least-covered, highest-risk code path. Prefer regression-style
          tests that exercise real edge cases over trivial line-count
          padding. Keep the change scoped to one area per run.

          If coverage is already healthy and no under-tested file stands
          out, call submit_summary with a one-line note and finish without
          committing — that's a normal, successful outcome.
        PROMPT
        cron_expression: "0 9 * * 5",
        pr_pileup_policy: "skip"
      }
    ].freeze

    belongs_to :user
    scope :owned_by, ->(user) { where(user_id: user.id) }
    has_many :scheduled_tasks, class_name: "ScheduledTasks::Task",
             foreign_key: :cron_template_id, inverse_of: :cron_template, dependent: :nullify

    # Transient, not persisted — see ScheduledTask#structured_intent.
    attr_accessor :structured_intent, :skill_validation_repository

    validates :name, presence: true, length: { maximum: 200 }
    validates :prompt, presence: true, if: -> { skill_name.blank? }
    validates :skill_name, format: { with: Syrus::Host::SkillCatalog.name_pattern }, allow_blank: true
    validate :prompt_or_skill, :skill_args_are_an_object, :skill_args_match_parameter_schema
    validates :schedule_expression, presence: true
    validates :pr_pileup_policy, presence: true, inclusion: { in: PR_PILEUP_POLICIES }
    validate  :schedule_expression_is_parseable_and_hourly

    before_validation :normalize_task_source
    before_validation :canonicalize_recurring_schedule

    scope :enabled_only, -> { where(enabled: true) }

    def self.seed_defaults_for(user)
      DEFAULT_TEMPLATES.each do |attrs|
        where(user_id: user.id).find_or_create_by!(name: attrs.fetch(:name)) do |template|
          template.assign_attributes(attrs)
        end
      end
    end

    def hourly_cron_expression
      legacy_cron_expression.presence || cron_expression
    end

    def schedule_explanation
      Schedules::RecurringSchedule.explain(schedule_expression, timezone: schedule_timezone)
    rescue ArgumentError
      nil
    end

    def next_fire_at(from: Time.current)
      Schedules::RecurringSchedule.next_fire_at(schedule_expression, timezone: schedule_timezone, from: from)
    rescue ArgumentError
      nil
    end

    private

    def normalize_task_source
      self.skill_args = {} if skill_name.blank?
    end

    def prompt_or_skill
      return unless prompt.present? && skill_name.present?

      errors.add(:base, "Choose either a prompt or a skill, not both")
    end

    def skill_args_are_an_object
      errors.add(:skill_args, "must be an object") unless skill_args.nil? || skill_args.is_a?(Hash)
    end

    def skill_args_match_parameter_schema
      return if skill_name.blank?
      if skill_validation_repository.nil?
        errors.add(:skill_name, "requires a repository validation context")
        return
      end

      resolution = Syrus::Host::SkillCatalog.resolve(repository: skill_validation_repository, name: skill_name, user: user)
      Syrus::Host::SkillCatalog.validate_arguments!(resolution, skill_args.presence || {})
    rescue *Syrus::Host::SkillCatalog.resolution_errors => e
      errors.add(:skill_name, "could not be resolved: #{e.message}")
    rescue *Syrus::Host::SkillCatalog.argument_errors => e
      errors.add(:skill_args, e.message)
    end

    def canonicalize_recurring_schedule
      input = schedule_input.presence || cron_expression.presence || legacy_cron_expression.presence || schedule_expression
      result = Schedules::CadencePreview.call(input: input, structured_intent: structured_intent, timezone: schedule_timezone, user: user)
      if result.valid?
        self.schedule_input = input
        self.schedule_format = result.format
        self.schedule_expression = result.expression
        self.schedule_timezone = result.timezone
        self.cron_expression = result.cron_expression
        self.legacy_cron_expression ||= result.cron_expression if result.cron_expression.present?
      else
        self.schedule_expression = nil
        errors.add(:schedule_input, result.errors.to_sentence)
      end
    end

    def schedule_expression_is_parseable_and_hourly
      return if schedule_expression.blank?

      schedule = Schedules::RecurringSchedule.from_expression(schedule_expression, timezone: schedule_timezone)
      schedule.validation_errors.each { |message| errors.add(:schedule_input, message) }
    rescue ArgumentError => e
      errors.add(:schedule_input, e.message)
    end
  end
end
