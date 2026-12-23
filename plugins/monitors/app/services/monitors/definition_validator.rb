require "time"

module Monitors
  # Validates and normalizes a monitor definition (DOC-49 section 4):
  # ordered steps with config, assertions, extracts and enabled state;
  # teardown steps; references to shared modules; declared variables. It
  # also resolves what the definition depends on (the target's credentials,
  # variables from earlier extracts, shared module versions) and reports
  # every problem as a typed Refusal at its path.
  class DefinitionValidator
    Outcome = Data.define(:definition, :refusals, :resolution) do
      def ok? = refusals.empty?
    end

    # What a validation pass shares with the step and assertion types.
    class Context
      attr_reader :report, :target

      def initialize(report:, target:)
        @report = report
        @target = target
        @module_uses = []
      end

      def module_use(name, path) = @module_uses << [ name.to_s, path ]
      attr_reader :module_uses
    end

    TOP_KEYS = %w[steps teardown modules variables].freeze
    STEP_KEYS = %w[id type config assertions extracts enabled disabled_reason disabled_until].freeze
    ASSERTION_ID_PATTERN = /\A[a-z][a-z0-9_]*\z/
    ID_PATTERN = /\A[a-z][a-z0-9_]{0,63}\z/
    NAME_PATTERN = /\A[a-z][a-z0-9_]*\z/
    EXTRACT_KEYS = %w[name source path].freeze

    def initialize(target:, credential_lookup: CredentialLookup)
      @target = target
      @credential_lookup = credential_lookup
    end

    def call(definition)
      @report = Report.new
      @context = Context.new(report: @report, target: @target)
      @resolution = { credentials: {}, variables: { defined: [], used: [] }, modules: {} }
      @step_ids = []
      @extract_names = []
      normalized = definition.is_a?(Hash) ? validate(definition.deep_stringify_keys) : not_an_object
      check_module_uses
      Outcome.new(definition: normalized, refusals: @report.refusals, resolution: @resolution)
    end

    private

    def not_an_object
      @report.add(:definition_not_object, [])
      nil
    end

    def validate(definition)
      definition.each_key { |key| @report.add(:definition_key_unknown, [ key ], key: key) unless TOP_KEYS.include?(key) }
      variables = validate_variables(definition["variables"])
      modules = validate_modules(definition["modules"])
      @resolution[:variables][:defined] = variables.keys
      @known_variables = variables.keys
      steps = validate_steps(definition["steps"], "steps", required: true)
      teardown = validate_steps(definition["teardown"], "teardown", required: false)
      @resolution[:variables][:used].uniq!
      { "steps" => steps, "teardown" => teardown, "modules" => modules, "variables" => variables }
    end

    def validate_variables(variables)
      return {} if variables.nil?
      unless variables.is_a?(Hash)
        @report.add(:variables_not_object, [ "variables" ])
        return {}
      end

      variables.each do |name, value|
        @report.add(:variable_name_invalid, [ "variables", name ], name: name) unless name.match?(NAME_PATTERN)
        @report.add(:variable_value_invalid, [ "variables", name ], name: name) unless Comparison.scalar?(value) && !value.nil? && !value.is_a?(Hash)
      end
      variables
    end

    def validate_modules(modules)
      return [] if modules.nil?
      unless modules.is_a?(Array)
        @report.add(:modules_not_list, [ "modules" ])
        return []
      end

      seen = []
      modules.each_with_index.filter_map do |entry, index|
        path = [ "modules", index ]
        next @report.add(:module_not_object, path) unless entry.is_a?(Hash)

        entry.each_key { |key| @report.add(:module_key_unknown, path, key: key) unless %w[name version].include?(key) }
        name = entry["name"].to_s
        @report.add(:module_duplicate, path, name: name) if seen.include?(name)
        seen << name
        resolve_module(name, entry["version"], path)
      end
    end

    # Pins an unversioned reference to the module's current version so a saved
    # definition always names the source it was validated against.
    def resolve_module(name, requested, path)
      shared_module = SharedModule.find_by(name: name)
      return @report.add(:module_unknown, path + [ "name" ], name: name) if shared_module.nil?

      version = requested.nil? ? shared_module.current_version : shared_module.versions.find_by(number: requested)
      return @report.add(:module_version_unknown, path + [ "version" ], name: name, version: requested.to_s) if version.nil?

      @resolution[:modules][name] = version.number
      { "name" => name, "version" => version.number }
    end

    def check_module_uses
      declared = @resolution[:modules].keys
      @context.module_uses.each do |name, path|
        @report.add(:module_not_declared, path, name: name) unless declared.include?(name)
      end
    end

    def validate_steps(steps, key, required:)
      if steps.nil?
        @report.add(:steps_not_list, [ key ]) if required
        return []
      end
      unless steps.is_a?(Array)
        @report.add(required ? :steps_not_list : :teardown_not_list, [ key ])
        return []
      end

      @report.add(:steps_empty, [ key ]) if required && steps.empty?
      steps.each_with_index.map { |step, index| validate_step(step, [ key, index ]) }.compact
    end

    def validate_step(step, path)
      return @report.add(:step_not_object, path) unless step.is_a?(Hash)

      step.each_key { |key| @report.add(:step_key_unknown, path, key: key) unless STEP_KEYS.include?(key) }
      id = validate_step_id(step["id"], path)
      step_type = StepTypes.fetch(step["type"])
      @report.add(:step_type_unknown, path + [ "type" ], type: step["type"].to_s) if step_type.nil?

      config = step["config"].nil? ? {} : step["config"]
      normalized_config = config
      if !config.is_a?(Hash)
        @report.add(:config_not_object, path + [ "config" ])
        normalized_config = {}
      elsif step_type
        step_type.validate_config(config, path: path + [ "config" ], context: @context)
        normalized_config = step_type.normalize_config(config)
        check_credentials(step_type, normalized_config, path + [ "config" ])
        check_variables(step_type, normalized_config, path + [ "config" ])
      end

      assertions = validate_assertions(step["assertions"], step_type, normalized_config, path + [ "assertions" ])
      extracts = validate_extracts(step["extracts"], step_type, normalized_config, path + [ "extracts" ])
      state = validate_enabled_state(step, path)
      { "id" => id, "type" => step["type"], "config" => normalized_config, "assertions" => assertions, "extracts" => extracts }.merge(state)
    end

    def validate_step_id(id, path)
      unless id.is_a?(String) && id.match?(ID_PATTERN)
        @report.add(:step_id_invalid, path + [ "id" ], id: id.to_s)
        return id
      end
      @report.add(:step_id_duplicate, path + [ "id" ], id: id) if @step_ids.include?(id)
      @step_ids << id
      id
    end

    def validate_assertions(assertions, step_type, config, path)
      return [] if assertions.nil?
      unless assertions.is_a?(Array)
        @report.add(:assertions_not_list, path)
        return []
      end

      ids = []
      assertions.each_with_index.filter_map do |assertion, index|
        validate_assertion(assertion, step_type, config, path + [ index ], ids, index)
      end
    end

    def validate_assertion(assertion, step_type, config, path, ids, index)
      return @report.add(:assertion_not_object, path) unless assertion.is_a?(Hash)

      type = AssertionTypes.fetch(assertion["type"])
      return @report.add(:assertion_type_unknown, path + [ "type" ], type: assertion["type"].to_s) if type.nil?

      assertion.each_key { |key| @report.add(:assertion_key_unknown, path, key: key) unless type.keys.include?(key) }
      id = assertion["id"].nil? ? "a#{index + 1}" : assertion["id"]
      @report.add(:assertion_id_invalid, path + [ "id" ], id: id.to_s) unless id.is_a?(String) && id.match?(ASSERTION_ID_PATTERN)
      @report.add(:assertion_id_duplicate, path + [ "id" ], id: id.to_s) if ids.include?(id)
      ids << id
      if step_type && !type.applies_to.include?(step_type.result_type(config))
        @report.add(:assertion_not_applicable, path + [ "type" ], type: type.type_name, step_type: step_type.result_type(config))
      end
      type.validate(assertion, path: path, report: @report)
      @context.module_use(assertion["module"], path + [ "module" ]) if type.type_name == "script" && assertion["module"]
      assertion.merge("id" => id)
    end

    def validate_extracts(extracts, step_type, config, path)
      return [] if extracts.nil?
      unless extracts.is_a?(Array)
        @report.add(:extracts_not_list, path)
        return []
      end

      sources = step_type ? step_type.extract_sources(config) : {}
      extracts.each_with_index.filter_map do |extract, index|
        validate_extract(extract, step_type, sources, path + [ index ])
      end
    end

    def validate_extract(extract, step_type, sources, path)
      return @report.add(:extract_not_object, path) unless extract.is_a?(Hash)

      extract.each_key { |key| @report.add(:extract_key_unknown, path, key: key) unless EXTRACT_KEYS.include?(key) }
      name = extract["name"]
      if name.is_a?(String) && name.match?(NAME_PATTERN)
        @report.add(:extract_name_duplicate, path + [ "name" ], name: name) if @extract_names.include?(name) || @known_variables.include?(name)
        @extract_names << name
        @known_variables = @known_variables + [ name ] unless @known_variables.include?(name)
      else
        @report.add(:extract_name_invalid, path + [ "name" ], name: name.to_s)
      end
      source = extract["source"].to_s
      if !sources.key?(source)
        @report.add(:extract_source_unknown, path + [ "source" ], source: source, step_type: step_type&.type_name.to_s)
      elsif sources[source] && extract["path"].to_s.strip.empty?
        @report.add(:extract_field_missing, path, field: "path")
      end
      extract
    end

    # Variables an extract defines are usable by later steps only, so a step's
    # templates are checked before its own extracts are added.
    def check_variables(step_type, config, path)
      step_type.template_strings(config).each do |string|
        string.scan(StepTypes::TEMPLATE_PATTERN).flatten.each do |name|
          @resolution[:variables][:used] << name
          @report.add(:variable_unresolved, path, name: name) unless @known_variables.include?(name)
        end
      end
    end

    def check_credentials(step_type, config, path)
      step_type.credential_refs(config).each do |ref|
        credential = @target&.credential_name_for(ref)
        next @report.add(:credential_not_on_target, path + [ "credential" ], name: ref.to_s) if credential.nil? && @target

        next unless credential

        @resolution[:credentials][ref] = credential
        case @credential_lookup.call(credential)
        when :missing then @report.add(:credential_unresolved, path + [ "credential" ], name: ref, credential: credential)
        when :ambiguous then @report.add(:credential_ambiguous, path + [ "credential" ], name: ref, credential: credential)
        end
      end
    end

    # Enabled state: a disabled step carries a reason and an optional expiry.
    def validate_enabled_state(step, path)
      enabled = step["enabled"].nil? ? true : step["enabled"]
      unless [ true, false ].include?(enabled)
        @report.add(:step_enabled_not_boolean, path + [ "enabled" ])
        enabled = true
      end
      return { "enabled" => true, "disabled_reason" => nil, "disabled_until" => nil } if enabled

      reason = step["disabled_reason"]
      @report.add(:disable_reason_required, path + [ "disabled_reason" ]) unless reason.is_a?(String) && !reason.strip.empty?
      { "enabled" => false, "disabled_reason" => reason, "disabled_until" => normalize_expiry(step["disabled_until"], path + [ "disabled_until" ]) }
    end

    def normalize_expiry(value, path)
      return nil if value.nil?

      Time.iso8601(value.to_s).utc.iso8601
    rescue ArgumentError
      @report.add(:disable_expiry_invalid, path, value: value.to_s)
      nil
    end
  end
end
