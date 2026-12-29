module DataInvariants
  # Each operation owns one short-lived connection.
  class Database
    Source = Data.define(:fingerprint, :revision)
    Revision = Data.define(:profile_id, :profile_updated_at, :credential_updated_at, :background)

    class Rejected < StandardError; end
    class Unavailable < StandardError; end
    class SourceChanged < Unavailable; end
    class InvalidSql < Unavailable; end
    class InvalidSchema < Unavailable; end
    class Interrupted < Unavailable; end
    class Unsupported < Unavailable; end

    def self.for(target, context:)
      adapter_for(target).new(target, context)
    end

    def self.adapter_for(target)
      { "mysql" => Mysql, "postgresql" => Postgresql, "syrus" => LocalMysql }.fetch(target.adapter) { raise Rejected }
    end

    def self.dialect(target) = target.adapter
    def self.reader(target) = target.replica_credential_id || target.credential_id

    def self.supported?(target)
      dialect(target).present?
    end

    def initialize(target, context)
      @target = target
      @target_id = target.id
      @credential_id = target.read_credential_id
      @context = context
    end

    def authorize_execution!(actor)
      raise Rejected unless current_source(actor, background: true)
    end

    def source_current?(source)
      source && current_source(context, background: source.revision.background, lock: true) == source
    end

    def authorized_source?(config)
      source = current_source(context, background: true, lock: true)
      source && config["credential_id"] == credential_id && config["source_fingerprint"] == source.fingerprint &&
        config["adapter"] == @target.adapter && config["target_id"] == @target.id
    end

    def each_row(sql, binds: [], timeout_ms: 5_000, &block)
      run(:select, sql, binds, timeout_ms, &block)
    end

    # Both passes see the same snapshot. Inspect driver metadata before a
    # row hash can collapse duplicate aliases, even for an empty result.
    def verify(sql, binds:, timeout_ms:, on_columns:, &block)
      run(:verify, sql, binds, timeout_ms, on_columns: on_columns, &block)
    end

    # Keep planning and both reads on one credential lease and connection.
    def preview(sql, binds:, timeout_ms:, on_plan:, on_columns:, before_dispatch: nil, &block)
      run(:preview, sql, binds, timeout_ms, on_plan: on_plan, on_columns: on_columns,
        before_dispatch: before_dispatch, &block)
    end

    def scan(pages)
      definition = pages.definition
      run(:scan, definition.query_sql, definition.query_binds, definition.evaluation.fetch("timeout_ms"),
        pages: pages, on_columns: pages.method(:columns!)) { |row, _| pages.add!(row) }
    end

    def explain(sql, binds: [], timeout_ms: 5_000, &block)
      run(:explain, sql, binds, timeout_ms, &block)
    end

    def schema(timeout_ms: 5_000, &block)
      sql = <<~SQL
        SELECT table_schema, table_name, column_name, data_type, is_nullable, ordinal_position
        FROM information_schema.columns WHERE table_schema = #{schema_expression}
        ORDER BY table_name, ordinal_position
      SQL
      run(:schema, sql, [], timeout_ms, &block)
    end

    def server_time(timeout_ms: 5_000)
      time = nil
      run(:server_time, clock_sql, [], timeout_ms) { |row| time = Time.at(BigDecimal(row.fetch("epoch").to_s)).utc }
      time || raise(Unavailable)
    end

    # Ascending lexicographic order. Strings carry no database collation.
    def compare_cursor(left, right)
      a = Array(left)
      b = Array(right)
      raise Rejected if a.empty? || a.size != b.size
      a.zip(b).each do |x, y|
        raise Rejected unless y.instance_of?(x.class) && cursor_value?(x) && cursor_value?(y)
      end

      (a <=> b) || raise(Rejected)
    end

    private

    attr_reader :credential_id, :context

    def each_pass(binds, on_columns, pages, budget, timeout_ms, &block)
      if pages
        return pages.each do |parameters, pass, targeted|
          query = Statement.compile(targeted, parameters) { |index| placeholder(index) } if targeted
          budget.query(timeout_ms, page: pass != :targeted) do |duration|
            block.call(parameters, pass, query, duration)
          end
        end
      end

      (on_columns ? 2 : 1).times do |pass|
        budget.query(timeout_ms) { |duration| block.call(binds, pass, nil, duration) }
      end
    end

    def cursor_value?(value)
      Time === value || Date === value || (Numeric === value && value.real? && value.finite?)
    end

    def source_fingerprint(host, port, database, username)
      ProfileBinding::Endpoint.new(host, port, database, username).fingerprint
    end

    def access(actor, background:)
      Syrus::Host::DatabaseProfiles.connections(context: actor, consumer: "data_invariants")
        &.invariant_access(@target.read_connection_id, background:)
    end

    def current_source(actor, background:, lock: false)
      return unless binding_current?(lock:)

      snapshot = access(actor, background:)&.resolve(lock:)
      resolved_source(snapshot, background:) if snapshot
    rescue Syrus::Host::DatabaseProfiles::Unavailable
      nil
    end

    def resolved_source(snapshot, background:)
      profile = snapshot.profile
      return unless profile.engine == @target.adapter && profile.credential_store_credential_id == credential_id

      fingerprint = source_fingerprint(profile.host, profile.port, profile.default_database, profile.username)
      Source.new(fingerprint, Revision.new(profile.id, profile.updated_at, snapshot.revision, background))
    end

    def with_client(timeout_ms, operation:)
      raise Unavailable unless binding_current?

      background = operation == :scan
      reader = access(context, background:)
      snapshot = reader&.resolve_for_use!(target_id: @target_id, operation:)
      source = resolved_source(snapshot, background:) if snapshot
      raise Unavailable unless source

      reader.with_session(snapshot, timeout_ms:, target_id: @target_id, operation:) do |session|
        yield session, source
        raise Unavailable unless background || binding_current?
      end
    end

    def binding_current?(lock: false)
      return false unless @target.connection_id && @target.replica_credential_id.nil? == @target.replica_connection_id.nil?

      fields = %w[adapter connection_id credential_id replica_connection_id replica_credential_id]
      Target.uncached { Target.lock(lock).exists?(@target.attributes.slice(*fields).merge(id: @target_id)) }
    end

    def run(operation, sql, binds, timeout_ms, on_columns: nil, on_plan: nil, before_dispatch: nil, pages: nil)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      rows = 0
      outcome = :rejected
      raise Rejected unless block_given? && Integer === timeout_ms && timeout_ms.between?(1, 60_000)
      raise Rejected unless DataInvariants.enabled? && CredentialStore.enabled? && credential_id&.positive?
      if context.chat? || context.surface == :api
        action = { preview: :test, verify: :edit, scan: :run }[operation]
        raise Rejected unless ActionPolicy.new(context).allowed?(action, target: @target)
      else
        raise Rejected unless context.surface == :admin && context.user&.admin? && !context.agent_actor
      end

      statement = Statement.compile(sql, binds) { |index| placeholder(index) }
      statement = "EXPLAIN #{statement}" if operation == :explain
      outcome = :interrupted
      source = nil
      failure = Unavailable
      budget = pages&.budget || RuntimeBudget.new(@target, &before_dispatch)
      budget.connect!
      timeout_ms = budget.timeout(timeout_ms)
      with_client(timeout_ms, operation:) do |client, resolved|
        source = resolved
        if pages
          raise Rejected unless resolved.fingerprint == pages.fingerprint

          pages.guard_source { source_current?(source) } if Target::EXTERNAL_ADAPTERS.include?(@target.adapter)
          observation = observe(client, budget, timeout_ms)
          pages.observe!(observation) do |bound_sql|
            bound = Statement.compile(bound_sql, pages.definition.binds) { |index| placeholder(index) }
            result = nil
            stream(client, budget, bound, pages.definition.binds, timeout_ms, nil, nil) { |row, _| result = row }
            result || raise(Unavailable)
          end
          if pages.definition.incremental
            statement = Statement.compile(pages.definition.query_sql, pages.definition.query_binds) { |index| placeholder(index) }
          end
        end
        if on_plan
          stream(client, budget, "EXPLAIN #{statement}", binds, timeout_ms, nil, before_dispatch) do |row, _|
            on_plan.call(row)
          end
        end
        stream(client, budget, statement, binds, timeout_ms, on_columns, before_dispatch, pages) do |row, pass|
          rows += 1
          on_columns ? yield(row, pass) : yield(row)
        end
        nil
      rescue StandardError => error
        # The credential broker sanitizes exceptions before returning control.
        failure = Rejected === error ? error.class : driver_failure(error)
        raise
      end

      budget.guard!
      outcome = :success
      on_columns ? source : rows
    rescue Rejected
      raise
    rescue StandardError
      outcome = :failed
      if operation == :verify && source && Target::EXTERNAL_ADAPTERS.include?(@target.adapter) && !source_current?(source)
        raise SourceChanged, cause: nil
      end

      # Driver exceptions can contain SQL, parameter values and connection details.
      raise (failure || Unavailable), cause: nil
    ensure
      Rails.logger.info({
        event: "data_invariants_query", target_id: @target_id, user_id: context.user&.id,
        operation: operation, outcome: outcome, rows: rows,
        duration_ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
      }.to_json)
    end
  end
end
