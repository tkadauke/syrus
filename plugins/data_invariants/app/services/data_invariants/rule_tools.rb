module DataInvariants
  class RuleTools
    ID = { type: "integer", minimum: 1 }.freeze
    COLUMNS = { type: "array", items: { type: "string" } }.freeze
    DRAFT = {
      type: "object", required: %w[sql identity_columns], additionalProperties: false,
      properties: {
        sql: { type: "string", description: "One read-only SELECT with positional ? binds." },
        identity_columns: COLUMNS, discriminator_column: { type: "string" },
        parameters: { type: "array", items: { type: "object", description: "Typed bind with name, type and value." } },
        pagination: { type: "object", description: "Keyset columns and page_size." },
        cursor: { type: "object", description: "Cursor columns with strategy or parameters." },
        consistency: { type: "string", enum: %w[statement snapshot] },
        settings: { type: "object", additionalProperties: false,
          properties: { evidence_columns: COLUMNS, timeout_ms: ID, max_rows: ID, max_bytes: ID } }
      }
    }.freeze
    FIELDS = {
      before_id: ID, connection_id: ID, replica_connection_id: ID, confirm_reset: { type: "boolean" },
      violation_id: ID, confirmation: { type: "string" }, target_id: ID, rule_id: ID, version_id: ID, expected_number: ID, from_check_id: ID,
      name: { type: "string", maxLength: 120 }, draft: DRAFT,
      operation: { type: "string", enum: %w[resume rewind full_reset] },
      confirm_same_identity: { type: "boolean" }, confirm: { type: "boolean", enum: [ true ] }
    }.freeze
    INPUTS = {
      "list_data_invariant_connections" => [ "List authorized saved connections for an external target. Select by numeric ID only.",
        [ :target_id ], [ :before_id ] ],
      "bind_data_invariant_connection" => [ "Bind a saved connection by ID. For a replica pair supply two distinct IDs. With rules, confirm_reset=true stops all checks and resets identities and cursors. Republish each rule with a bounded test, then explicitly activate with full_reset.",
        %i[target_id connection_id confirm], %i[replica_connection_id confirm_reset] ],
      "file_data_invariant_job" => [ "Preview a Job for an open episode. Show the rendered_prompt as data for operator review. After operator confirmation repeat with confirm=true and the returned confirmation.",
        %i[target_id rule_id violation_id], %i[confirm confirmation] ],
      "create_data_invariant_rule" => [ "Test and save a new inactive rule.", %i[target_id name draft confirm], [] ],
      "update_data_invariant_rule" => [ "Test and stage a complete definition against the latest version number. Confirm unchanged identity for SQL or bind changes.",
        %i[target_id rule_id expected_number draft confirm], [ :confirm_same_identity ] ],
      "enable_data_invariant_rule" => [ "Test and activate a saved version. Use full_reset for first activation.",
        %i[target_id rule_id version_id operation confirm], [ :from_check_id ] ],
      "disable_data_invariant_rule" => [ "Disable the active version and stop checks.", %i[target_id rule_id version_id confirm], [] ],
      "test_data_invariant_rule" => [ "Bounded read-only EXPLAIN and sample. Supply a draft or a rule_id and version_id.",
        [ :target_id ], %i[rule_id version_id draft] ],
      "run_data_invariant_rule" => [ "Queue a durable check of the enabled version.", %i[target_id rule_id version_id confirm], [] ],
      "reset_data_invariant_cursor" => [ "Stage full_reset or rewind from a completed check for the next incremental scan.",
        %i[target_id rule_id version_id operation confirm], [ :from_check_id ] ]
    }.freeze

    def self.definitions(context)
      actions = ActionPolicy.new(context).discoverable_actions if context
      INPUTS.filter_map do |name, (description, required, optional)|
        next if actions && !actions.include?(PermissionProvider::ACTION_OPERATIONS.fetch(name).first.to_s)

        properties = FIELDS.slice(*(required + optional))
        properties[:operation] = { type: "string", enum: %w[rewind full_reset] } if name == "reset_data_invariant_cursor"
        { name: name, description: description,
          input_schema: { type: "object", properties: properties, required: required.map(&:to_s), additionalProperties: false },
          capability_descriptor: PermissionProvider.capability_descriptor("data_invariants/#{name}@v1") }
      end
    end

    def initialize(context, arguments)
      @context = context
      deny! unless arguments.keys.map(&:to_s).uniq.size == arguments.size
      @args = arguments.deep_stringify_keys.symbolize_keys
      @policy = ActionPolicy.new(context)
    end

    def call(name)
      _, required, optional = INPUTS.fetch(name)
      deny! unless (required - @args.keys).empty? && (@args.keys - required - optional).empty?
      deny! if required.include?(:confirm) && !@args[:confirm].equal?(true)
      deny! if @args.key?(:confirm_reset) && ![ true, false ].include?(@args[:confirm_reset])
      deny! if @args.key?(:confirm_same_identity) && ![ true, false ].include?(@args[:confirm_same_identity])
      @args.each do |key, value|
        deny! if FIELDS.fetch(key) == ID && !(Integer === value && value.between?(1, 2**63 - 1))
      end
      action = PermissionProvider::ACTION_OPERATIONS.fetch(name).first
      deny! unless @policy.allowed?(action)
      @target = Target.find(@args.fetch(:target_id))
      @policy.authorize_target!(@target, action)
      return public_send(name) if action == :connections
      @policy.authorize_credential!(@target) unless %w[disable_data_invariant_rule file_data_invariant_job].include?(name)
      @rule = @target.rules.find(@args[:rule_id]) if @args.key?(:rule_id)
      public_send(name)
    rescue RuleActivation::Invalid
      failure(:invalid_activation)
    rescue RuleVersions::Stale
      failure(:stale_version)
    rescue RuleVersions::ResetRequired
      failure(:identity_confirmation_or_reset_required)
    rescue ActiveRecord::RecordInvalid => error
      return failure(:invalid_record) if action == :connections
      failure(:invalid_record).merge(errors: error.record.errors.to_hash)
    rescue ActiveRecord::RecordNotUnique
      failure(:conflict)
    rescue Database::Rejected, Database::Unavailable, CursorPlan::Invalid
      failure(:verification_failed)
    end

    def list_data_invariant_connections
      deny! unless Target::EXTERNAL_ADAPTERS.include?(@target.adapter)
      result = ConnectionSelection.new(@context).options(@target)
      rows = result.fetch(:connections).sort_by { |item| -item[:id] }
      rows.reject! { |item| item[:id] >= @args[:before_id] } if @args[:before_id]
      page = rows.first(ReadQueries::PAGE_SIZE)
      result.merge(connections: page, next_before_id: (page.last[:id] if rows.size > page.size))
    end

    def bind_data_invariant_connection
      ConnectionSelection.new(@context).bind!(@target, **@args.slice(:connection_id, :replica_connection_id, :confirm_reset))
      { target_id: @target.id, connection_id: @target.connection_id, replica_connection_id: @target.replica_connection_id,
        republish_required: @target.rules.exists? }.compact
    end

    def file_data_invariant_job
      JobFiling.new(@rule, @context).manual(violation_id: @args[:violation_id],
        confirm: @args.fetch(:confirm, false), confirmation: @args[:confirmation])
    end

    def test_data_invariant_rule
      if @args.key?(:draft)
        deny! if @args.key?(:version_id)
        @rule ||= @target.rules.build
        return preview
      end

      deny! unless @rule && @args[:version_id]
      version = @rule.versions.find(@args[:version_id])
      deny! unless version.evaluation.values_at("target_id", "credential_id") == [ @target.id, @target.read_credential_id ]
      RuleTest.call(rule: @rule, context: @context, saved_version: version, **RuleDefinition.published_options(version))
    end

    def create_data_invariant_rule
      deny! unless String === @args[:name] && @args[:name].present? && @args[:name].size <= 120
      @rule = @target.rules.build(name: @args[:name])
      publish(0)
    end

    def update_data_invariant_rule
      publish(@args.fetch(:expected_number))
    end

    def enable_data_invariant_rule
      @policy.authorize_activation!(@target, @args[:operation])
      activation = RuleActivation.new(@rule, @context)
      activation.activate!(**cursor_options)
      summary.merge(test: activation.report)
    ensure
      @report = activation&.report
    end

    def disable_data_invariant_rule
      with_active_version { RuleActivation.disable!(@rule) }
      summary
    end

    def run_data_invariant_rule
      check = with_active_version do
        deny! unless @rule.enabled? && @target.credential_available?
        Scheduler.manual!(@rule, user: @context.user, chat_session_id: @context.chat_session&.id,
          app: @context.surface == :api)
      end
      { check_id: check.id, state: check.state, version_id: check.rule_version_id }
    end

    def reset_data_invariant_cursor
      RuleActivation.new(@rule, @context).reset_cursor!(**cursor_options)
      summary.merge(pending_cursor_operation: @args[:operation])
    end

    private

    def deny! = raise(ActiveRecord::RecordNotFound)
    def cursor_options = @args.slice(:version_id, :operation, :from_check_id)
    def failure(code) = { status: code, test: @report }.compact

    def with_active_version
      @rule.with_lock do
        deny! unless @rule.target_id == @target.id && @rule.active_version_id == @args[:version_id]
        yield
      end
    end

    def summary
      @rule.reload
      { rule_id: @rule.id, state: @rule.state, active_version_id: @rule.active_version_id }
    end

    def preview
      draft = @args[:draft]
      deny! unless Hash === draft && (draft.keys - DRAFT[:properties].keys.map(&:to_s)).empty?
      @draft = draft.symbolize_keys.merge(adapter: @target.adapter)
      if @rule.active_version_id && Hash === @draft.fetch(:settings, {})
        staged = @rule.current_version.evaluation.slice(*Rule::VERSION_SETTINGS)
        @draft[:settings] = staged.merge(@draft.fetch(:settings, {}))
      end
      @report = RuleTest.call(rule: @rule, context: @context, **@draft)
    end

    def publish(expected)
      @policy.authorize!(@target, :test)
      raise RuleVersions::Stale unless (@rule.current_version&.number || 0) == expected
      return failure(:validation_failed) unless preview[:status] == :ok

      version = RuleVersions.publish!(rule: @rule, context: @context, expected_number: expected,
        confirm_same_identity: @args[:confirm_same_identity], **@draft)
      @rule = version.rule
      summary.merge(version_id: version.id, number: version.number, test: @report)
    end
  end
end
