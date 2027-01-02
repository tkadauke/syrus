module Monitors
  # The single entry point for creating and changing monitors, targets and
  # shared modules. The UI and the MCP tools both call it, so a change one
  # accepts is a change the other accepts. It validates a definition, resolves
  # credentials, variables and modules, creates immutable versions, diffs them,
  # and holds any change that loosens a check as a pending version until an
  # operator approves it. It refuses with typed Refusals, never free text.
  class RuleService
    SETTING_KEYS = %i[interval_minutes after_deploy alert_policy notification_channels product_regression_handling].freeze
    TARGET_KEYS = %i[name base_url allowed_hosts credential_refs revision_source repository_id].freeze

    # Record errors that have a code of their own; any other becomes
    # record_invalid with the attribute and the error type.
    ATTRIBUTE_CODES = {
      "monitor.interval_minutes" => ->(_error) { Refusal.new(:interval_out_of_range, path: [ "interval_minutes" ], min: Monitor::INTERVAL_RANGE.min, max: Monitor::INTERVAL_RANGE.max) },
      "monitor.alert_policy" => ->(_error) { Refusal.new(:alert_policy_invalid, path: [ "alert_policy" ], allowed: Monitor::ALERT_POLICIES) },
      "monitor.product_regression_handling" => ->(_error) { Refusal.new(:product_regression_handling_invalid, path: [ "product_regression_handling" ], allowed: Monitor::PRODUCT_REGRESSION_HANDLING) },
      "monitor.notification_channels" => ->(_error) { Refusal.new(:notification_channel_invalid, path: [ "notification_channels" ]) }
    }.freeze

    UpdateOutcome = Data.define(:monitor, :version, :diff) do
      # True when the change loosens a check and waits for approval.
      def held_for_approval? = !version.nil? && version.pending?
    end

    TemplateOutcome = Data.define(:template, :version, :monitor_outcomes)

    # `dry_run_proof` is the rule that a saved definition passed a dry run
    # (DryRunProof); it is a seam only for specs that are about something else.
    # `script_checker` type-checks the scripts of a definition and the source of
    # a shared module (ScriptTypeCheck); a type error refuses the save.
    def initialize(credential_lookup: CredentialLookup, dry_run_proof: DryRunProof, run_launcher: RunLauncher.new, script_checker: ScriptTypeCheck)
      @script_checker = script_checker
      @credential_lookup = credential_lookup
      @dry_run_proof = dry_run_proof
      @run_launcher = run_launcher
    end

    # --- definitions -------------------------------------------------------

    # Validates a definition against a target and resolves what it depends on.
    # The value is the DefinitionValidator::Outcome.
    def validate_definition(definition, target:)
      outcome = DefinitionValidator.new(target: target, credential_lookup: @credential_lookup).call(definition)
      return Result.refused(outcome.refusals) unless outcome.ok?

      type_errors = @script_checker.definition(outcome.definition)
      type_errors.empty? ? Result.ok(outcome) : Result.refused(type_errors)
    end

    # Runs an unsaved definition against its target without creating a version.
    # The result is a queued dry-run record, kept apart from history and
    # incidents; a passing one is what lets the same definition be saved.
    def dry_run(definition, target:)
      validated = validate_definition(definition, target: target)
      return Result.refused(validated.refusals) unless validated.ok?

      @run_launcher.dry_run(target: target, definition: validated.value.definition)
    end

    # The structural diff of two saved versions, or of two definitions.
    def diff(before, after)
      Diff.call(definition_of(before), definition_of(after))
    end

    # Whether a change loosens a check. This is the one classifier; versions
    # created through #update_monitor use it.
    def classify(before, after) = diff(before, after)

    # --- targets -----------------------------------------------------------

    def create_target(attributes, actor: nil)
      save_target(Target.new, attributes, actor: actor)
    end

    def update_target(target, attributes = nil, actor: nil, **keyword_attributes)
      attributes ||= keyword_attributes
      save_target(target, attributes, actor: actor)
    end

    # --- monitors ----------------------------------------------------------

    def create_template(name:, definition:, variable_names:, actor: nil)
      template = Template.new(name: name)
      refusals = record_refusals(template, "template") + template_refusals(definition, variable_names)
      return Result.refused(refusals) if refusals.any?

      Template.transaction do
        template.save!
        version = template.versions.create!(number: 1, definition: definition, variable_names: variable_names, created_by_user_id: actor_id(actor))
        template.update!(current_version: version)
        Result.ok(TemplateOutcome.new(template: template, version: version, monitor_outcomes: []))
      end
    end

    # A template edit and every derived monitor version are one transaction.
    # Each rendered definition goes through the normal update path, including
    # loosening approval classification. Template validation checks the rendered
    # definition before propagation, so callers do not need to manufacture a
    # separate dry-run proof for every derived monitor.
    def update_template(template, definition:, variable_names:, monitor_variables: {}, actor: nil)
      refusals = template_refusals(definition, variable_names)
      unless monitor_variables.is_a?(Hash) && monitor_variables.values.all? { |values| values.is_a?(Hash) }
        refusals << Refusal.new(:template_variables_invalid, path: [ "monitor_variables" ])
      end
      return Result.refused(refusals) if refusals.any?

      result = nil
      Template.transaction do
        template.lock!
        monitors = template.monitors.order(:id).lock.to_a
        yield monitors if block_given?
        rows = monitor_variables.stringify_keys.transform_values(&:stringify_keys)
        unknown_monitor_ids = rows.keys - monitors.map { |monitor| monitor.id.to_s }
        if unknown_monitor_ids.any?
          result = Result.refused(unknown_monitor_ids.map { |id| Refusal.new(:monitor_unknown, id: id) })
          raise ActiveRecord::Rollback
        end
        rows_changed = monitors.any? { |monitor| rows.key?(monitor.id.to_s) && rows[monitor.id.to_s] != monitor.template_variables.to_h }
        if template.current_version&.definition == definition && template.current_version&.variable_names == variable_names && !rows_changed
          result = Result.refused([ Refusal.new(:no_change) ])
          raise ActiveRecord::Rollback
        end
        version = template.versions.create!(number: (template.versions.maximum(:number) || 0) + 1, definition: definition, variable_names: variable_names, created_by_user_id: actor_id(actor))
        template.update!(current_version: version)
        outcomes = []
        monitors.each do |monitor|
          variables = rows.fetch(monitor.id.to_s, monitor.template_variables.to_h.slice(*variable_names)).stringify_keys
          missing = variable_names - variables.keys
          extra = variables.keys - variable_names
          if missing.any? || extra.any?
            issues = missing.map { |name| Refusal.new(:template_variable_missing, path: [ "monitor_variables", monitor.id.to_s, name ], name: name) }
            issues += extra.map { |name| Refusal.new(:template_variable_unknown, path: [ "monitor_variables", monitor.id.to_s, name ], name: name) }
            result = Result.refused(issues)
            raise ActiveRecord::Rollback
          end
          monitor.update!(template_variables: variables)
          updated = apply_update(monitor, definition: TemplateRenderer.call(definition, variables), settings: {}, actor: actor, proof_required: false)
          unless updated.ok?
            next if updated.refusals.map(&:code) == [ :no_change ]

            result = updated
            raise ActiveRecord::Rollback
          end
          outcomes << updated.value
        end
        result = Result.ok(TemplateOutcome.new(template: template, version: version, monitor_outcomes: outcomes))
      end
      result
    end

    def create_monitor_from_template(name:, target:, template:, variables:, settings: {}, actor: nil)
      version = template.current_version
      return Result.refused([ Refusal.new(:template_version_required) ]) unless version
      missing = version.variable_names - variables.to_h.keys
      extra = variables.to_h.keys - version.variable_names
      issues = missing.map { |key| Refusal.new(:template_variable_missing, path: [ "variables", key ], name: key) }
      issues += extra.map { |key| Refusal.new(:template_variable_unknown, path: [ "variables", key ], name: key) }
      return Result.refused(issues) if issues.any?

      result = nil
      Monitor.transaction do
        template.lock!
        if template.current_version_id != version.id
          result = Result.refused([ Refusal.new(:version_not_based_on_current) ])
          raise ActiveRecord::Rollback
        end
        result = create_monitor(name: name, target: target, definition: TemplateRenderer.call(version.definition, variables.to_h), settings: settings, actor: actor)
        raise ActiveRecord::Rollback unless result.ok?

        result.value.monitor.update!(template: template, template_variables: variables)
      end
      result
    end

    def create_monitor(name:, target:, definition:, settings: {}, actor: nil)
      monitor = Monitor.new({ name: name, target: target }.merge(setting_attributes(settings)))
      refusals = record_refusals(monitor, "monitor")
      validated = validate_definition(definition, target: target)
      refusals += validated.refusals
      return Result.refused(refusals) if refusals.any?

      missing_proof = @dry_run_proof.call(target: target, definition: validated.value.definition)
      return Result.refused([ missing_proof ]) if missing_proof

      Monitor.transaction do
        monitor.save!
        version = build_version(monitor, validated.value.definition, nil, actor)
        version.save!
        monitor.update!(current_version: version)
        Result.ok(UpdateOutcome.new(monitor: monitor, version: version, diff: classification_for(version)))
      end
    end

    # Applies settings immediately and, when a definition is given, saves it
    # as a new version: current at once, or pending when it loosens a check.
    # A new version needs a passing dry run of exactly that definition.
    def update_monitor(monitor, definition: nil, settings: {}, actor: nil)
      apply_update(monitor, definition: definition, settings: settings, actor: actor, proof_required: true)
    end

    # Starts a run outside the schedule. Refused with run_in_flight, naming the
    # run in the way, when the monitor already has one.
    def run_now(monitor)
      launched = @run_launcher.call(monitor, trigger: "manual")
      launched.ok? ? Result.ok(launched.value.run) : Result.refused(launched.refusals)
    end

    # An operator approves a held version; it becomes current only now.
    def approve(version, actor:)
      decide(version, actor: actor, state: "approved", reason: nil)
    end

    def reject(version, actor:, reason: nil)
      decide(version, actor: actor, state: "rejected", reason: reason)
    end

    # Disables or enables one step of the current definition. Every disable and
    # every extension of its expiry loosens the check and is held for approval.
    def set_step_enabled(monitor, step_id:, enabled:, reason: nil, until_time: nil, actor: nil)
      current = monitor.current_version
      return Result.refused([ Refusal.new(:definition_required) ]) if current.nil?

      definition = current.definition.deep_dup
      step = (definition["steps"] + definition["teardown"]).find { |candidate| candidate["id"] == step_id }
      return Result.refused([ Refusal.new(:step_id_invalid, path: [ "step_id" ], id: step_id.to_s) ]) if step.nil?

      step["enabled"] = enabled
      step["disabled_reason"] = enabled ? nil : reason
      step["disabled_until"] = enabled ? nil : until_time&.utc&.iso8601
      apply_update(monitor, definition: definition, settings: {}, actor: actor, proof_required: enabled)
    end

    # Disables or enables a whole monitor. A disable or expiry extension is
    # recorded as a pending version so it uses the same approval path as every
    # other loosening; re-enabling and shortening an expiry apply immediately.
    def set_monitor_enabled(monitor, enabled:, reason: nil, until_time: nil, actor: nil)
      return Result.refused([ Refusal.new(:monitor_not_disabled) ]) if enabled && monitor.enabled?

      if !enabled && monitor_disable_loosening?(monitor, until_time)
        return hold_monitor_disable(monitor, reason: reason, until_time: until_time, actor: actor)
      end

      monitor.assign_attributes(
        enabled: enabled,
        disabled_reason: enabled ? nil : reason,
        disabled_until: enabled ? nil : until_time
      )
      refusals = record_refusals(monitor, "monitor")
      return Result.refused(refusals) if refusals.any?

      monitor.save!
      Result.ok(UpdateOutcome.new(monitor: monitor, version: nil, diff: nil))
    end

    # --- checks ------------------------------------------------------------

    # Each check answers what the matching operation would answer, without
    # saving or starting anything: the tools ask before they offer a
    # confirmation, so a card is never shown for a change that cannot be made.
    # A check that mutates runs the real operation inside a transaction that is
    # rolled back, so it cannot disagree with the operation it stands for. The
    # value of an accepted check is what the operation would have returned.

    def check_create_monitor(...) = rehearse { create_monitor(...) }
    def check_create_monitor_from_template(...) = rehearse { create_monitor_from_template(...) }

    def check_update_monitor(monitor, ...)
      rehearse { update_monitor(monitor, ...) }
    ensure
      monitor.reload
    end

    def check_set_step_enabled(monitor, ...)
      rehearse { set_step_enabled(monitor, ...) }
    ensure
      monitor.reload
    end

    def check_set_monitor_enabled(monitor, ...)
      rehearse { set_monitor_enabled(monitor, ...) }
    ensure
      monitor.reload
    end

    def check_run_now(monitor) = @run_launcher.check(monitor, trigger: "manual")

    def check_acknowledge_failure(failure, ...)
      rehearse { acknowledge_failure(failure, ...) }
    ensure
      failure.reload
    end
    alias_method :check_acknowledge_incident, :check_acknowledge_failure

    # --- shared modules ----------------------------------------------------

    def create_shared_module(name:, source:, description: nil, actor: nil)
      shared_module = SharedModule.new(name: name, description: description)
      refusals = record_refusals(shared_module, "shared_module") + source_refusals(source)
      refusals += @script_checker.shared_module(name: name.to_s, source: source) if refusals.empty?
      return Result.refused(refusals) if refusals.any?

      SharedModule.transaction do
        shared_module.save!
        version = shared_module.versions.create!(number: 1, source: source, created_by_user_id: actor_id(actor))
        shared_module.update!(current_version: version)
        Result.ok(version)
      end
    end

    def update_shared_module(shared_module, source:, actor: nil)
      refusals = source_refusals(source)
      return Result.refused(refusals) if refusals.any?

      shared_module.with_lock do
        next Result.refused([ Refusal.new(:no_change) ]) if shared_module.source == source

        type_errors = @script_checker.shared_module(name: shared_module.name, source: source)
        next Result.refused(type_errors) if type_errors.any?

        number = (shared_module.versions.maximum(:number) || 0) + 1
        version = shared_module.versions.create!(number: number, source: source, created_by_user_id: actor_id(actor))
        shared_module.update!(current_version: version)
        Result.ok(version)
      end
    end

    # --- runs --------------------------------------------------------------

    # Cancels a run. A queued run ends at once; a running run is asked to stop
    # and ends when its runner finishes it as cancelled (or is interrupted if the
    # runner is gone). A run that has ended cannot be cancelled.
    def cancel_run(run, reason: "operator_request")
      run.with_lock do
        next Result.refused(Refusal.new(:run_not_cancellable, state: run.state)) unless run.in_flight?

        run.cancellation_reason = reason.to_s
        if run.queued?
          run.record_cancellation!
        else
          run.cancel_requested_at ||= Time.current
          run.save!
        end
        Result.ok(run)
      end
    rescue ActiveRecord::RecordInvalid => error
      Result.refused(record_refusals(error.record, "run"))
    end

    # Asks every in-flight run of a monitor to stop, for example because it was
    # disabled. Returns the runs that were asked.
    def cancel_runs_of(monitor, reason:)
      Run.in_flight.where(monitor_id: monitor.id).filter_map do |run|
        cancel_run(run, reason: reason).then { |outcome| outcome.value if outcome.ok? }
      end
    end

    # --- failures ---------------------------------------------------------

    # Acknowledges an open failure: someone has seen it and says why. The
    # reason is required, and a failure can be acknowledged once. It stays
    # open until its monitor passes twice in a row.
    def acknowledge_failure(failure, reason:, actor: nil)
      failure.with_lock do
        next Result.refused(Refusal.new(:incident_not_open, state: failure.state)) unless failure.open?
        next Result.refused(Refusal.new(:incident_already_acknowledged)) if failure.acknowledged?

        text = reason.to_s.strip
        next Result.refused(Refusal.new(:acknowledgement_reason_required, path: [ "reason" ])) if text.empty?

        failure.update!(acknowledged_at: Time.current, acknowledged_by_id: actor_id(actor), acknowledgement_reason: text)
        Result.ok(failure)
      end
    end
    alias_method :acknowledge_incident, :acknowledge_failure

    private

    def template_refusals(definition, variable_names)
      names = Array(variable_names)
      refusals = []
      unless variable_names.is_a?(Array) && names.uniq == names && names.all? { |name| name.is_a?(String) && name.match?(DefinitionValidator::NAME_PATTERN) }
        refusals << Refusal.new(:template_variables_invalid, path: [ "variable_names" ])
        return refusals
      end
      used = TemplateRenderer.variables(definition)
      (used - names).each { |name| refusals << Refusal.new(:template_variable_undeclared, path: [ "definition" ], name: name) }
      (names - used).each { |name| refusals << Refusal.new(:template_variable_unused, path: [ "variable_names" ], name: name) }
      return refusals if refusals.any?

      rendered = TemplateRenderer.call(definition, names.index_with { |name| "template_#{name}" })
      validated = validate_definition(rendered, target: nil)
      refusals + validated.refusals
    end

    def rehearse
      result = nil
      Monitor.transaction(requires_new: true) do
        result = yield
        raise ActiveRecord::Rollback
      end
      result
    end

    # Pausing a step needs no dry run because it removes execution. Resuming it
    # does: the enabled definition must have been exercised as a whole.
    def apply_update(monitor, definition:, settings:, actor:, proof_required:)
      monitor.with_lock do
        monitor.assign_attributes(setting_attributes(settings))
        refusals = record_refusals(monitor, "monitor")
        validated = definition.nil? ? nil : validate_definition(definition, target: monitor.target)
        refusals += validated.refusals if validated
        next Result.refused(refusals) if refusals.any?
        next Result.refused([ Refusal.new(:no_change) ]) if validated.nil? && !monitor.changed?

        version = nil
        diff = nil
        if validated
          current = monitor.current_version
          if current && current.definition == validated.value.definition
            next Result.refused([ Refusal.new(:no_change) ]) unless monitor.changed?
          else
            missing_proof = proof_required && @dry_run_proof.call(target: monitor.target, definition: validated.value.definition)
            next Result.refused([ missing_proof ]) if missing_proof

            version = build_version(monitor, validated.value.definition, current, actor)
            version.save!
            diff = classification_for(version)
          end
        end
        monitor.current_version = version if version&.usable_as_current?
        monitor.save!
        cancel_runs_of(monitor, reason: "monitor_changed") if version&.usable_as_current?
        Result.ok(UpdateOutcome.new(monitor: monitor, version: version, diff: diff))
      end
    end

    def definition_of(value) = value.respond_to?(:definition) ? value.definition : value

    def actor_id(actor) = actor.respond_to?(:id) ? actor.id : actor

    def setting_attributes(settings)
      settings.to_h.symbolize_keys.slice(*SETTING_KEYS)
    end

    def classification_for(version)
      Diff.call(version.base_version&.definition, version.definition)
    end

    def monitor_disable_loosening?(monitor, until_time)
      return true if monitor.enabled?

      DisableExpiry.extended?(monitor.disabled_until, until_time)
    end

    def hold_monitor_disable(monitor, reason:, until_time:, actor:)
      monitor.with_lock do
        original = monitor.attributes.slice("enabled", "disabled_reason", "disabled_until")
        monitor.assign_attributes(enabled: false, disabled_reason: reason, disabled_until: until_time)
        refusals = record_refusals(monitor, "monitor")
        monitor.assign_attributes(original)
        return Result.refused(refusals) if refusals.any?

        base = monitor.current_version
        kind = monitor.enabled? ? :monitor_disabled : :monitor_disable_extended
        before = { "enabled" => monitor.enabled?, "disabled_reason" => monitor.disabled_reason, "disabled_until" => monitor.disabled_until&.utc&.iso8601 }
        after = { "enabled" => false, "disabled_reason" => reason, "disabled_until" => until_time&.utc&.iso8601 }
        change = Diff::Change.new(kind: kind, section: "monitor", step_id: nil, assertion_id: nil, before: before, after: after)
        version = monitor.versions.build(
          number: (monitor.versions.maximum(:number) || 0) + 1,
          base_version: base,
          definition: base.definition,
          loosening: true,
          approval_state: "pending",
          changes_summary: [ change.to_h ],
          created_by_user_id: actor_id(actor)
        )
        version.save!
        Result.ok(UpdateOutcome.new(monitor: monitor, version: version, diff: Diff::Result.new(changes: [ change ])))
      end
    end

    # A version waits for approval exactly when it loosens a check against the
    # version it was based on. The first version of a monitor loosens nothing.
    def build_version(monitor, definition, base, actor)
      diff = Diff.call(base&.definition, definition)
      number = (monitor.versions.maximum(:number) || 0) + 1
      monitor.versions.build(
        number: number,
        base_version: base,
        definition: definition,
        loosening: diff.loosening?,
        approval_state: approval_state_for(diff.loosening?),
        changes_summary: diff.to_summary,
        created_by_user_id: actor_id(actor)
      )
    end

    def approval_state_for(loosening) = loosening ? "pending" : "not_required"

    def decide(version, actor:, state:, reason:)
      monitor = version.monitor
      monitor.with_lock(requires_new: true) do
        version.reload(lock: true)
        next Result.refused([ Refusal.new(:version_not_pending, state: version.approval_state) ]) unless version.pending?

        if state == "approved"
          next Result.refused([ Refusal.new(:version_not_based_on_current) ]) unless version.base_version_id == monitor.current_version_id
          next Result.refused([ Refusal.new(:disable_expired) ]) if version.disable_expired?

          revalidated = validate_definition(version.definition, target: monitor.target)
          next Result.refused(revalidated.refusals) unless revalidated.ok?
        end
        version.update!(approval_state: state, decided_by_user_id: actor_id(actor), decided_at: Time.current, decision_reason: reason)
        if state == "approved"
          monitor.update!(current_version: version)
          monitor_change = version.changes_summary.find { |change| %w[monitor_disabled monitor_disable_extended].include?(change["kind"]) }
          if monitor_change
            after = monitor_change.fetch("after")
            monitor.update!(enabled: false, disabled_reason: after["disabled_reason"], disabled_until: after["disabled_until"])
            cancel_runs_of(monitor, reason: "monitor_disabled")
          else
            cancel_runs_of(monitor, reason: "monitor_changed")
          end
        end
        Result.ok(version)
      end
    rescue ActiveRecord::RecordInvalid => error
      # A deadline can pass during definition validation. Roll the decision
      # back before returning the same refusal as an already expired choice.
      raise unless error.record.equal?(monitor) && monitor.errors.of_kind?(:disabled_until, :not_in_future)

      Result.refused([ Refusal.new(:disable_expired) ])
    end

    def save_target(target, attributes, actor:)
      target.assign_attributes(attributes.to_h.symbolize_keys.slice(*TARGET_KEYS))
      refusals = record_refusals(target, "target") + target_credential_refusals(target, actor: actor)
      return Result.refused(refusals) if refusals.any?

      target.save!
      Result.ok(target)
    end

    # Every credential a target names must exist in the credential store.
    def target_credential_refusals(target, actor:)
      bindings = credential_bindings(target.credential_refs, actor: actor)
      refusals = Array(target.credential_refs).each_with_index.filter_map do |ref, index|
        next unless ref.is_a?(Hash) && ref["credential"].present?

        path = [ "credential_refs", index, "credential" ]
        case bindings.fetch(ref["credential"].to_s).fetch(:status)
        when :missing then Refusal.new(:credential_unresolved, path: path, name: ref["name"].to_s, credential: ref["credential"])
        when :ambiguous then Refusal.new(:credential_ambiguous, path: path, name: ref["name"].to_s, credential: ref["credential"])
        end
      end
      pin_target_credentials(target, bindings) if refusals.empty?
      refusals
    end

    # Binding a credential to a long-lived target is a management operation.
    # Authenticated callers may name only credentials they can manage; internal
    # rule-service callers without an actor retain the existing lookup seam.
    def credential_bindings(refs, actor:)
      names = Array(refs).filter_map { |ref| ref["credential"].to_s if ref.is_a?(Hash) && ref["credential"].present? }.uniq
      unless actor
        return names.index_with do |name|
          matches = ::CredentialStore::Credential.active.where(name: name).limit(2).to_a.reject(&:expired?)
          status = matches.one? ? :ok : (matches.empty? ? @credential_lookup.call(name) : :ambiguous)
          { status: status, id: matches.one? ? matches.first.id : nil }
        end
      end

      matches = ::CredentialStore::ManagementAuthorization.new(actor).visible_scope
        .active.where(name: names).to_a.reject(&:expired?).group_by(&:name)
      names.index_with do |name|
        credentials = matches.fetch(name, [])
        status = credentials.one? ? :ok : (credentials.empty? ? :missing : :ambiguous)
        { status: status, id: credentials.one? ? credentials.first.id : nil }
      end
    end

    def pin_target_credentials(target, bindings)
      target.credential_refs = Array(target.credential_refs).map do |ref|
        next ref unless ref.is_a?(Hash) && ref["credential"].present?

        ref.merge("credential_id" => bindings.fetch(ref["credential"].to_s).fetch(:id))
      end
    end

    def source_refusals(source)
      return [ Refusal.new(:module_source_blank, path: [ "source" ]) ] if source.to_s.strip.empty?
      return [ Refusal.new(:module_source_too_large, path: [ "source" ], max_bytes: SharedModuleVersion::SOURCE_MAX_BYTES) ] if source.to_s.bytesize > SharedModuleVersion::SOURCE_MAX_BYTES

      []
    end

    # Runs a record's validations and turns each error into a Refusal.
    def record_refusals(record, kind)
      return [] if record.valid?

      record.errors.map do |error|
        builder = ATTRIBUTE_CODES["#{kind}.#{error.attribute}"]
        builder ? builder.call(error) : Refusal.new(:record_invalid, path: [ error.attribute ], record: kind, attribute: error.attribute.to_s, reason: error.type.to_s)
      end.uniq
    end
  end
end
