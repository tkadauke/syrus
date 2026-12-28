module Monitors
  # A typed reason the rule service declined something. The code and its
  # fields are the contract: callers branch on `code` and read `fields`, and
  # the message is only a translation of them, never parsed.
  class Refusal
    # code => the fields the code always carries, besides `path`.
    CODES = {
      definition_not_object: [],
      definition_key_unknown: %i[key],
      definition_required: [],
      target_unknown: %i[id],
      template_unknown: %i[id],
      template_version_required: [],
      template_variables_invalid: [],
      template_variable_missing: %i[name],
      template_variable_unknown: %i[name],
      template_variable_undeclared: %i[name],
      template_variable_unused: %i[name],
      pack_target_field_required: %i[field],
      pack_credential_required: %i[credential],
      pack_provider_invalid: %i[provider],
      pack_worker_os_invalid: %i[worker_os],
      pack_provider_matrix_empty: [],
      steps_not_list: [],
      steps_empty: [],
      teardown_not_list: [],
      step_not_object: [],
      step_key_unknown: %i[key],
      step_id_invalid: %i[id],
      step_id_duplicate: %i[id],
      step_type_unknown: %i[type],
      step_enabled_not_boolean: [],
      config_not_object: [],
      config_key_unknown: %i[key],
      config_field_missing: %i[field],
      config_field_invalid: %i[field expected],
      config_field_out_of_range: %i[field min max],
      config_field_not_allowed: %i[field allowed],
      config_field_exclusive: %i[fields],
      poll_step_not_pollable: %i[type],
      url_invalid: %i[value],
      host_not_allowed: %i[host],
      assertions_not_list: [],
      assertion_not_object: [],
      assertion_key_unknown: %i[key],
      assertion_type_unknown: %i[type],
      assertion_not_applicable: %i[type step_type],
      assertion_id_invalid: %i[id],
      assertion_id_duplicate: %i[id],
      assertion_field_missing: %i[field],
      assertion_field_invalid: %i[field],
      comparison_operator_unknown: %i[operator],
      regex_operator_not_supported: %i[operator],
      comparison_value_invalid: %i[operator],
      extracts_not_list: [],
      extract_not_object: [],
      extract_key_unknown: %i[key],
      extract_name_invalid: %i[name],
      extract_name_duplicate: %i[name],
      extract_source_unknown: %i[source step_type],
      extract_field_missing: %i[field],
      variables_not_object: [],
      variable_name_invalid: %i[name],
      variable_value_invalid: %i[name],
      variable_unresolved: %i[name],
      credential_not_on_target: %i[name],
      credential_unresolved: %i[name credential],
      credential_ambiguous: %i[name credential],
      disable_reason_required: [],
      disable_expiry_invalid: %i[value],
      modules_not_list: [],
      module_not_object: [],
      module_key_unknown: %i[key],
      module_unknown: %i[name],
      module_version_unknown: %i[name version],
      module_duplicate: %i[name],
      module_not_declared: %i[name],
      interval_out_of_range: %i[min max],
      alert_policy_invalid: %i[allowed],
      product_regression_handling_invalid: %i[allowed],
      notification_channel_invalid: [],
      no_change: [],
      version_not_pending: %i[state],
      version_not_based_on_current: [],
      version_of_other_record: [],
      module_source_blank: [],
      module_source_too_large: %i[max_bytes],
      script_type_error: %i[module line column ts_code message],
      type_checker_unavailable: [],
      type_checker_failed: [],
      monitor_has_no_version: [],
      run_trigger_invalid: %i[trigger],
      run_in_flight: %i[run_id],
      dry_run_required: %i[latest],
      run_not_found: [],
      run_again_unavailable: [],
      run_state_invalid: %i[state expected],
      run_not_cancellable: %i[state],
      incident_unknown: [],
      monitor_unknown: %i[id],
      monitor_not_disabled: [],
      settings_not_object: [],
      administrator_required: [],
      investigation_already_started: %i[investigation_id],
      target_repository_unlinked: %i[target_id],
      investigation_job_not_created: [],
      investigation_unknown: [],
      investigation_not_started: %i[state],
      investigation_not_reported: %i[state],
      verdict_invalid: %i[allowed],
      summary_invalid: %i[max],
      evidence_not_list: [],
      evidence_reference_invalid: %i[allowed],
      evidence_reference_unknown: %i[kind id],
      proposal_required: [],
      proposal_not_object: [],
      proposal_kind_invalid: %i[allowed],
      proposal_field_missing: %i[field],
      proposal_field_too_long: %i[field max],
      proposal_settings_invalid: %i[allowed],
      proposal_deploy_unknown: %i[id],
      proposal_missing: [],
      proposal_already_decided: %i[decision],
      fix_job_not_filed: [],
      incident_not_open: %i[state],
      incident_already_acknowledged: [],
      acknowledgement_reason_required: [],
      operation_unknown: %i[operation],
      step_unknown: %i[step_id phase],
      step_result_duplicate: %i[step_id],
      outcome_invalid: %i[outcome],
      outcome_fields_invalid: %i[outcome],
      artifact_kind_unknown: %i[kind],
      artifact_too_large: %i[max_bytes],
      artifact_content_invalid: %i[kind],
      results_incomplete: %i[missing],
      revision_source_missing: [],
      revision_unreadable: %i[reason],
      revision_invalid: %i[reason],
      record_invalid: %i[record attribute reason]
    }.freeze

    attr_reader :code, :path, :fields

    def initialize(code, path: [], **fields)
      code = code.to_sym
      expected = CODES.fetch(code) { raise ArgumentError, "unknown refusal code #{code.inspect}" }
      missing = expected - fields.keys
      raise ArgumentError, "refusal #{code} needs #{missing.join(', ')}" if missing.any?

      @code = code
      @path = Array(path).map(&:to_s).freeze
      @fields = fields.freeze
    end

    def message(locale: I18n.locale)
      values = fields.transform_values { |value| value.is_a?(Array) ? value.join(", ") : value }
      values[:module] = values[:module] ? "(#{values[:module]}) " : "" if code == :script_type_error
      values[:reason] = I18n.t("monitors.record_errors.#{values[:reason]}", locale: locale, default: values[:reason].to_s) if code == :record_invalid
      I18n.t("monitors.refusals.#{code}", locale: locale, path: path.join("."), **values)
    end

    def to_h = { code: code, path: path, fields: fields }

    def ==(other) = other.is_a?(Refusal) && other.to_h == to_h
    alias_method :eql?, :==
    def hash = to_h.hash
  end
end
