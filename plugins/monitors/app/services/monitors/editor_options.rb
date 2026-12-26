module Monitors
  # What the editor offers as choices: the step and assertion types, the
  # settings' allowed values, the targets and the shared modules.
  module EditorOptions
    def self.call
      {
        step_types: StepTypes.names,
        assertion_types: AssertionTypes.names,
        alert_policies: Monitor::ALERT_POLICIES,
        product_regression_handling: Monitor::PRODUCT_REGRESSION_HANDLING,
        interval_range: { min: Monitor::INTERVAL_RANGE.min, max: Monitor::INTERVAL_RANGE.max },
        targets: TargetView.all,
        modules: SharedModule.includes(:current_version).order(:name).map { |shared| { name: shared.name, version_number: shared.current_version&.number } },
        templates: Template.includes(:current_version).order(:name).map { |template| { id: template.id, name: template.name, version_number: template.current_version&.number, variable_names: template.current_version&.variable_names || [] } }
      }
    end
  end
end
