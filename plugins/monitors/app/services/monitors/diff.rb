require "time"

module Monitors
  # A structural comparison of two normalized definitions. Each change names
  # what happened to which step or assertion and whether it loosens a check.
  # A change is loosening when it removes an assertion or a step, widens a
  # deadline or a latency budget, relaxes an assertion's comparison, or
  # disables a step or extends a disable. Everything else is informational.
  class Diff
    LOOSENING_KINDS = %i[
      assertion_removed step_removed deadline_widened latency_widened
      assertion_relaxed step_disabled step_disable_extended
      monitor_disabled monitor_disable_extended
    ].freeze

    Change = Data.define(:kind, :section, :step_id, :assertion_id, :before, :after) do
      def loosening? = LOOSENING_KINDS.include?(kind)

      def to_h
        { "kind" => kind.to_s, "section" => section, "step_id" => step_id, "assertion_id" => assertion_id,
          "loosening" => loosening?, "before" => before, "after" => after }
      end
    end

    Result = Data.define(:changes) do
      def loosening_changes = changes.select(&:loosening?)
      def loosening? = loosening_changes.any?
      def kinds = changes.map(&:kind).uniq
      def to_summary = changes.map(&:to_h)
    end

    SECTIONS = %w[steps teardown].freeze

    def self.call(old_definition, new_definition) = new.call(old_definition, new_definition)

    def call(old_definition, new_definition)
      old_definition ||= {}
      new_definition ||= {}
      @changes = []
      SECTIONS.each { |section| diff_section(section, Array(old_definition[section]), Array(new_definition[section])) }
      diff_whole("modules", old_definition["modules"], new_definition["modules"], [])
      diff_whole("variables", old_definition["variables"], new_definition["variables"], {})
      Result.new(changes: @changes.freeze)
    end

    private

    def add(kind, section, step_id = nil, assertion_id = nil, before: nil, after: nil)
      @changes << Change.new(kind: kind, section: section, step_id: step_id, assertion_id: assertion_id, before: before, after: after)
    end

    def diff_whole(section, before, after, empty)
      add(:"#{section}_changed", section, before: before, after: after) if (before || empty) != (after || empty)
    end

    def diff_section(section, old_steps, new_steps)
      old_by_id = old_steps.index_by { |step| step["id"] }
      new_by_id = new_steps.index_by { |step| step["id"] }
      (old_by_id.keys - new_by_id.keys).each { |id| add(:step_removed, section, id, before: old_by_id[id]) }
      (new_by_id.keys - old_by_id.keys).each { |id| add(:step_added, section, id, after: new_by_id[id]) }
      (old_by_id.keys & new_by_id.keys).each { |id| diff_step(section, old_by_id[id], new_by_id[id]) }
    end

    def diff_step(section, old_step, new_step)
      id = old_step["id"]
      if old_step["type"] != new_step["type"]
        # A different kind of step is a different check; the old one is gone.
        return add(:step_removed, section, id, before: old_step, after: new_step)
      end

      step_type = StepTypes.fetch(old_step["type"])
      diff_config(section, id, step_type, old_step["config"] || {}, new_step["config"] || {})
      diff_assertions(section, id, new_step, old_step["assertions"] || [], new_step["assertions"] || [])
      diff_extracts(section, id, old_step["extracts"] || [], new_step["extracts"] || [])
      diff_enabled_state(section, id, old_step, new_step)
    end

    def diff_config(section, id, step_type, old_config, new_config)
      return if old_config == new_config

      widened = step_type ? widened_deadlines(step_type, old_config, new_config) : []
      widened.each { |key, before, after| add(:deadline_widened, section, id, before: { key => before }, after: { key => after }) }
      add(:step_config_changed, section, id, before: old_config, after: new_config) if widened.empty? || old_config.except(*widened.map(&:first)) != new_config.except(*widened.map(&:first))
    end

    # [key, before, after] for each deadline the new config allows to run
    # longer than the old one, or removes the bound from.
    def widened_deadlines(step_type, old_config, new_config)
      own = step_type.deadline_keys.filter_map do |key|
        before = old_config[key]
        after = new_config[key]
        [ key, before, after ] if before.is_a?(Numeric) && (after.nil? || (after.is_a?(Numeric) && after > before))
      end
      inner_old = old_config["step"]
      inner_new = new_config["step"]
      return own unless inner_old.is_a?(Hash) && inner_new.is_a?(Hash) && inner_old["type"] == inner_new["type"]

      inner_type = StepTypes.fetch(inner_old["type"])
      own + (inner_type ? widened_deadlines(inner_type, inner_old["config"] || {}, inner_new["config"] || {}) : [])
    end

    def diff_assertions(section, step_id, new_step, old_assertions, new_assertions)
      old_by_id = old_assertions.index_by { |assertion| assertion["id"] }
      new_by_id = new_assertions.index_by { |assertion| assertion["id"] }
      (old_by_id.keys - new_by_id.keys).each { |id| add(:assertion_removed, section, step_id, id, before: old_by_id[id]) }
      (new_by_id.keys - old_by_id.keys).each { |id| add(:assertion_added, section, step_id, id, after: new_by_id[id]) }
      (old_by_id.keys & new_by_id.keys).each { |id| diff_assertion(section, step_id, old_by_id[id], new_by_id[id]) }
    end

    def diff_assertion(section, step_id, old_assertion, new_assertion)
      return if old_assertion == new_assertion

      kind = assertion_change_kind(old_assertion, new_assertion)
      add(kind, section, step_id, old_assertion["id"], before: old_assertion, after: new_assertion)
    end

    def assertion_change_kind(old_assertion, new_assertion)
      old_type = AssertionTypes.fetch(old_assertion["type"])
      new_type = AssertionTypes.fetch(new_assertion["type"])
      return :assertion_relaxed if old_type.nil? || new_type.nil? || old_type.type_name != new_type.type_name
      return :assertion_relaxed if old_type.subject(old_assertion) != new_type.subject(new_assertion)

      old_comparison = old_type.comparison(old_assertion)
      new_comparison = new_type.comparison(new_assertion)
      # An opaque assertion (a script, a stored schema) cannot be compared, so
      # any change to it counts as a relaxation.
      return old_type.relaxation_code if old_comparison.nil? || new_comparison.nil?

      Comparison.relaxed?(old_comparison, new_comparison) ? new_type.relaxation_code : :assertion_changed
    end

    def diff_extracts(section, step_id, old_extracts, new_extracts)
      add(:extracts_changed, section, step_id, before: old_extracts, after: new_extracts) if old_extracts != new_extracts
    end

    def diff_enabled_state(section, step_id, old_step, new_step)
      old_enabled = old_step["enabled"] != false
      new_enabled = new_step["enabled"] != false
      state = { "enabled" => new_enabled, "disabled_reason" => new_step["disabled_reason"], "disabled_until" => new_step["disabled_until"] }
      before = { "enabled" => old_enabled, "disabled_reason" => old_step["disabled_reason"], "disabled_until" => old_step["disabled_until"] }
      return if before == state

      if new_enabled
        add(:step_enabled, section, step_id, before: before, after: state)
      elsif old_enabled
        add(:step_disabled, section, step_id, before: before, after: state)
      elsif disable_extended?(old_step["disabled_until"], new_step["disabled_until"])
        add(:step_disable_extended, section, step_id, before: before, after: state)
      else
        add(:step_disable_changed, section, step_id, before: before, after: state)
      end
    end

    def disable_extended?(before, after)
      return false if before.nil?
      return true if after.nil?

      Time.iso8601(after) > Time.iso8601(before)
    end
  end
end
