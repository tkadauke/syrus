module App
  class ProviderAvailability
    CACHE_TTL = 10.minutes
    DISPLAY_EVIDENCE_SCAN_LIMIT = 50
    USAGE_LIMIT_EVIDENCE_SCAN_LIMIT = 100
    AUTH_ERROR_WINDOW = 7.days
    # A refused model stays refused until someone changes the model or the
    # plan, so this window is generous. A later success on the same
    # provider/model suppresses it, which is how recovery is detected.
    MODEL_UNSUPPORTED_WINDOW = 7.days
    LATEST_PROVIDER_RUN_INDEX = "idx_runs_user_provider_state_recent"
    TERMINAL_RUN_STATES = %w[succeeded failed].freeze
    @cache_mutex = Mutex.new
    @process_cache = {}

    def self.for_user(user, provider, provider_account: nil, now: Time.current, cached: true, resolve_default_account: true, batch: nil)
      provider_account ||= user&.default_provider_account(provider) if resolve_default_account
      return PerformanceLogging.phase("provider_availability.status", provider: provider, cached: false) { new(user: user, provider: provider, provider_account: provider_account, now: now, batch: batch).status } unless cached

      key = cache_key(user, provider, provider_account: provider_account)
      return nil unless key

      cache = Current.provider_availability_cache ||= {}
      return cache[key] if cache.key?(key)

      cache[key] = PerformanceLogging.phase("provider_availability.for_user", provider: provider, cached: true) do
        fetch_process_cache(key, now: now) do
          PerformanceLogging.phase("provider_availability.status", provider: provider, cached: true) { new(user: user, provider: provider, provider_account: provider_account, now: now).status }
        end
      end
    end

    def self.broadcast_changed(user:, provider:, provider_account: nil, now: Time.current)
      return unless user && provider.present?

      clear_cache!(user: user, provider: provider)
      # clear_cache!(user:, provider:) only busts this class's own
      # per-user cache. ProviderCircuitBreaker.call(..., include_logs: false)
      # keeps its own process-level cache (keyed by provider, 30s TTL) that
      # the `cached: false` below does NOT bypass — without this, a Run
      # failure/success recorded microseconds before this broadcast (the
      # common case: this method is called from that same Run's
      # after_update_commit callback) can read back a decision computed
      # just before the triggering evidence existed, and that stale
      # "closed" decision then sticks for retry gates (RetryWorkflowEnqueuer,
      # SmartRetryEnqueuer, etc.) for up to 30 more seconds regardless of
      # how many further failures land in that window.
      ProviderCircuitBreaker.clear_read_cache!
      availability = for_user(user, provider, provider_account: provider_account, now: now, cached: false)
      payload = {
        provider: provider,
        provider_account: provider_account&.safe_reference,
        availability: availability
      }.compact
      AppEvents.broadcast(
        user: user,
        type: "provider_availability.changed",
        resource: "provider_availability",
        id: provider,
        changed: [ "provider_availability" ],
        payload: payload
      )
      wakeup_options = { provider: provider, user: user }
      wakeup_options[:provider_account] = provider_account if provider_account
      ProviderAvailabilityWakeup.call(**wakeup_options)
      availability
    end

    def self.clear_cache!(user: nil, provider: nil)
      cache = Current.provider_availability_cache
      unless user && provider.present?
        cache&.clear
        clear_process_cache!
        return
      end

      user_id = user.respond_to?(:id) ? user.id : user
      provider = provider.to_s
      cache&.delete_if { |key, _| key[0] == user_id && key[1] == provider }
      delete_process_cache_if { |key| key[0] == user_id && key[1] == provider }
    end

    def self.cache_key(user, provider, provider_account: nil)
      return if user.blank? || provider.blank?

      [ user.id, provider.to_s, provider_account&.public_id ]
    end

    def self.fetch_process_cache(key, now:)
      entry = @cache_mutex.synchronize do
        cached = @process_cache[key]
        cached if cached && cached[:expires_at] > now
      end
      return entry[:value] if entry

      value = yield
      @cache_mutex.synchronize do
        @process_cache[key] = { value: value, expires_at: now + CACHE_TTL }
      end
      value
    end

    def self.delete_process_cache(key)
      @cache_mutex.synchronize { @process_cache.delete(key) }
    end

    def self.delete_process_cache_if(&block)
      @cache_mutex.synchronize { @process_cache.delete_if { |key, _| block.call(key) } }
    end

    def self.clear_process_cache!
      @cache_mutex.synchronize do
        @process_cache = {}
      end
      ProviderCircuitBreaker.clear_read_cache!
    end

    def initialize(user:, provider:, provider_account: nil, now: Time.current, batch: nil)
      @user = user
      @provider = provider.to_s
      @provider_account = provider_account
      @now = now
      @batch = batch
    end

    def status
      PerformanceLogging.phase("provider_availability.compute", provider: provider) do
        compute_status
      end
    end

    def compute_status
      return nil if user.blank? || provider.blank?

      auth_signal = PerformanceLogging.phase("provider_availability.auth_error_signal", provider: provider) { auth_error_signal }
      return auth_error_status(auth_signal) if auth_signal

      model_signal = PerformanceLogging.phase("provider_availability.model_unsupported_signal", provider: provider) { model_unsupported_signal }
      return model_unsupported_status(model_signal) if model_signal

      usage_signal = PerformanceLogging.phase("provider_availability.usage_limit_signal", provider: provider) { usage_limit_signal }
      return usage_limit_status(usage_signal) if usage_signal

      rate_limit_evidence_signal = PerformanceLogging.phase("provider_availability.rate_limit_evidence_signal", provider: provider) { current_rate_limit_signal }
      return rate_limited_status(rate_limit_evidence_signal) if rate_limit_evidence_signal

      latest_signal = PerformanceLogging.phase("provider_availability.latest_provider_run_signal", provider: provider) { latest_provider_run_signal }
      return rate_limited_status(latest_signal) if latest_signal

      circuit = PerformanceLogging.phase("provider_availability.circuit_breaker", provider: provider) do
        account = provider_account || (batch ? batch.provider_account_for(provider) : user.default_provider_account(provider))
        options = { now: now, include_logs: false }
        options.merge!(user: user, provider_account: account) if account
        options[:batch] = batch if account && batch&.account_scoped?
        ProviderCircuitBreaker.call(provider, **options)
      end
      return open_status(circuit) if circuit.open? && !circuit.usage_limit?

      available_status
    end

    def self.all_for_user(user, now: Time.current)
      PerformanceLogging.phase("provider_availability.all_for_user") do
        providers = User.agent_providers
        batch = Batch.new(user: user, providers: providers, now: now)
        providers.index_with do |provider|
          provider_account = batch.provider_account_for(provider)
          PerformanceLogging.phase("provider_availability.all_for_user.provider", provider: provider) do
            key = cache_key(user, provider, provider_account: provider_account)
            cache = Current.provider_availability_cache ||= {}
            cache[key] ||= fetch_process_cache(key, now: now) do
              new(user: user, provider: provider, provider_account: provider_account, now: now, batch: batch).status
            end
          end
        end
      end
    end

    def self.latest_terminal_run_id(scope)
      scope = provider_run_scope_for_latest(scope)
      state_queries = terminal_run_state_queries(scope, columns: [ :id, :finished_at, :updated_at ])
      sql = <<~SQL.squish
        SELECT id FROM (#{state_queries.join(" UNION ALL ")}) terminal_candidates
        ORDER BY finished_at DESC, updated_at DESC, id DESC
        LIMIT 1
      SQL

      Run.connection.select_value(sql)&.to_i
    end

    def self.latest_terminal_run_ids(scopes_by_provider, by_account: false)
      state_queries = scopes_by_provider.flat_map do |_provider, scope|
        terminal_run_state_queries(
          provider_run_scope_for_latest(scope),
          columns: [ :id, :agent_provider, :provider_account_id, :finished_at, :updated_at ]
        )
      end
      return {} if state_queries.empty?

      # Bound compound statements even for a large set of named accounts.
      rows = state_queries.each_slice(400).flat_map { |queries| Run.connection.select_all(queries.join(" UNION ALL ")).to_a }
      grouped = rows.group_by do |row|
        by_account ? row.values_at("agent_provider", "provider_account_id") : row.fetch("agent_provider")
      end
      grouped.transform_values do |candidates|
        candidates.max_by do |row|
          [ row.fetch("finished_at"), row.fetch("updated_at"), row.fetch("id").to_i ]
        end.fetch("id").to_i
      end
    end

    def self.terminal_run_state_queries(scope, columns:)
      TERMINAL_RUN_STATES.map.with_index do |state, index|
        query = scope
          .where(state: state)
          .where.not(finished_at: nil)
          .order(finished_at: :desc, updated_at: :desc, id: :desc)
          .limit(1)
          .select(*columns)
        "SELECT * FROM (#{query.to_sql}) terminal_state_#{index}"
      end
    end

    def self.provider_run_scope_for_latest(scope)
      return scope unless ActiveRecord::Base.connection.adapter_name.downcase.include?("mysql")

      scope.from(Arel.sql("#{Run.quoted_table_name} FORCE INDEX (#{LATEST_PROVIDER_RUN_INDEX})"))
    end

    private

    attr_reader :user, :provider, :provider_account, :now, :batch

    # Loads the provider-scoped inputs once for the whole bootstrap request.
    # The individual inspectors still own all interpretation and payload logic;
    # this object only replaces their repeated, identical database reads.
    class Batch
      def initialize(user:, providers:, now:, accounts: nil)
        @user = user
        @providers = providers.map(&:to_s)
        @now = now
        @accounts = accounts
        @provider_accounts_by_provider = if accounts
          accounts.transform_values { |rows| rows.find(&:enabled?) }
        else
          user.enabled_provider_accounts.where(provider_key: @providers).in_position_order
            .each_with_object({}) { |account, defaults| defaults[account.provider_key] ||= account }
        end
      end

      def account_scoped? = !@accounts.nil?

      def recent_failures_for(account)
        @failures ||= Run.where(user_id: user.id, state: "failed", provider_account_id: @accounts.values.flatten.map(&:id))
          .where("finished_at >= ?", now - ProviderCircuitBreaker::WINDOW)
          .select(:id, :job_id, :user_id, :provider_account_id, :step_id, :agent_provider, :agent_outcome, :state, :finished_at, :updated_at, :model, :artifacts)
          .includes(:run_diagnostic, :run_failure_classification).group_by(&:provider_account_id)
        @failures.fetch(account.id, EMPTY)
      end

      def provider_account_for(provider)
        provider_accounts_by_provider[provider.to_s]
      end

      def evidence_for(provider, provider_account: nil)
        rows = evidence_by_provider.fetch(provider.to_s, EMPTY)
        provider_account ? rows.select { |row| row.account_id == provider_account.public_id } : rows
      end

      def usage_limit_runs_for(provider, provider_account: nil)
        rows = usage_limit_runs_by_provider.fetch(provider.to_s, EMPTY)
        provider_account ? rows.select { |run| run.provider_account_id == provider_account.id } : rows
      end

      def latest_terminal_run_for(provider, provider_account: nil)
        rows = terminal_runs_by_provider.fetch(provider.to_s, EMPTY)
        rows.find { |run| provider_account.nil? || run.provider_account_id == provider_account.id }
      end

      private

      EMPTY = [].freeze

      attr_reader :user, :providers, :now, :provider_accounts_by_provider

      def evidence_by_provider
        @evidence_by_provider ||= begin
          # Repaired rows must not crowd an unrepaired failure out of the retry gate.
          partition = account_scoped? ? "provider, account_id, status, (repair_status IS NULL)" : "provider, account_id, status"
          ranked = ProviderAvailabilityEvidence
            .where(user: user, provider: providers)
            .select(
              "provider_availability_evidences.id, " \
              "ROW_NUMBER() OVER (PARTITION BY #{partition} ORDER BY observed_at DESC, id DESC) AS evidence_rank"
            )
          evidence_ids = ProviderAvailabilityEvidence
            .from(ranked, :ranked_evidence)
            .where("evidence_rank <= ?", USAGE_LIMIT_EVIDENCE_SCAN_LIMIT)
            .pluck("ranked_evidence.id")
          ProviderAvailabilityEvidence
            .where(id: evidence_ids)
            .includes(:run)
            .order(observed_at: :desc, id: :desc)
            .to_a
            .group_by(&:provider)
        end
      end

      def usage_limit_runs_by_provider
        @usage_limit_runs_by_provider ||= begin
          ranked = Run
            .where(user_id: user.id, agent_provider: providers, state: "failed")
            .where("runs.finished_at >= ?", now - ProviderCircuitBreaker::USAGE_LIMIT_WINDOW)
            .left_outer_joins(:run_failure_classification)
            .where(
              "runs.agent_outcome = ? OR run_failure_classifications.classification = ?",
              ProviderUsageLimit::OUTCOME,
              ProviderUsageLimit::CLASSIFICATION
            )
            .select(
              "runs.id, " \
              "ROW_NUMBER() OVER (PARTITION BY runs.agent_provider, runs.provider_account_id ORDER BY runs.finished_at DESC, runs.updated_at DESC, runs.id DESC) AS provider_rank"
            )
          # Rank ids only, then load the rows by id and order them in Ruby:
          # sorting whole runs rows drags their agent diffs through MySQL's
          # sort buffer (see Workflows::StepPreloader).
          run_ids = Run.from(ranked, :ranked_runs).where("provider_rank <= 50").pluck("ranked_runs.id")
          Run
            .where(id: run_ids)
            .includes(:run_diagnostic, :run_failure_classification, :step, :provider_account, :user)
            .to_a
            .sort_by { |run| [ run.finished_at.to_f, run.updated_at.to_f ] }
            .reverse
            .group_by(&:agent_provider)
        end
      end

      def terminal_runs_by_provider
        @terminal_runs_by_provider ||= begin
          scopes = {}
          providers.each do |provider|
            accounts = account_scoped? ? Array(@accounts[provider]).select(&:enabled?) : [ provider_account_for(provider) ]
            accounts = [ nil ] if accounts.empty?
            accounts.each do |account|
              scope = Run.where(user_id: user.id, agent_provider: provider)
              scopes[[ provider, account&.id ]] = account ? scope.where(provider_account_id: account.id) : scope
            end
          end
          ids = ProviderAvailability.latest_terminal_run_ids(scopes, by_account: account_scoped?)
          Run.where(id: ids.values.compact)
            .includes(:run_diagnostic, :run_failure_classification, :step)
            .group_by(&:agent_provider)
        end
      end
    end

    UsageLimitSignal = Data.define(:run, :model, :reason, :evidence)
    RateLimitSignal = Data.define(:run, :reason, :evidence)
    AuthErrorSignal = Data.define(:evidence)
    ModelUnsupportedSignal = Data.define(:evidence)

    def open_status(circuit)
      {
        provider: provider,
        label: provider_label,
        model: circuit.model,
        state: "open",
        open: true,
        usage_exhausted: false,
        retry_after: circuit.retry_after&.iso8601,
        reason: circuit.reason.presence || "Provider appears temporarily unavailable.",
        message: transient_message(circuit),
        usage: usage_snapshot,
        evidence: latest_evidence_payload
      }.merge(pause_metadata)
    end

    def available_status
      usage = usage_snapshot
      evidence = latest_evidence_payload
      return nil if usage.blank? && evidence.blank?

      {
        provider: provider,
        label: provider_label,
        model: nil,
        state: "available",
        open: false,
        usage_exhausted: false,
        retry_after: nil,
        reason: nil,
        message: "#{provider_label} is available.",
        usage: usage,
        evidence: evidence
      }.merge(pause_metadata)
    end

    def rate_limited_status(signal)
      observed_at = signal.run ? (signal.run.finished_at || signal.run.updated_at || now) : (signal.evidence&.observed_at || now)
      retry_after = observed_at + ProviderCircuitBreaker::OPEN_FOR
      {
        provider: provider,
        label: provider_label,
        model: nil,
        state: "rate_limited",
        open: true,
        usage_exhausted: false,
        retry_after: retry_after.iso8601,
        reason: signal.reason,
        message: "#{provider_label} is rate-limited. Syrus will treat #{provider_label} as unavailable until a later #{provider_label} run completes without a rate-limit failure.",
        usage: usage_snapshot,
        evidence: latest_evidence_payload(primary: signal.evidence&.summary)
      }.merge(pause_metadata)
    end

    def auth_error_status(signal)
      {
        provider: provider,
        label: provider_label,
        model: nil,
        state: "auth_error",
        open: true,
        usage_exhausted: false,
        retry_after: nil,
        reason: "Provider authentication expired.",
        message: "#{provider_label} credentials need reauthorization. Open agent settings to sign in again.",
        usage: usage_snapshot,
        evidence: latest_evidence_payload(primary: signal.evidence.summary)
      }.merge(pause_metadata)
    end

    # Deliberately `open: true`, same as auth_error: that is what makes
    # ProviderRouting::AvailabilitySelector skip this provider and hand the
    # work to the next candidate instead of retrying a refusal.
    def model_unsupported_status(signal)
      model = signal.evidence.model.presence
      {
        provider: provider,
        label: provider_label,
        model: model,
        state: "model_unsupported",
        open: true,
        usage_exhausted: false,
        retry_after: nil,
        reason: "Provider refused the requested model.",
        message: "#{provider_label} refused #{model ? "the #{model} model" : "the requested model"} for this account. " \
                 "Choose a model this account can use, or route these runs to another provider.",
        usage: usage_snapshot,
        evidence: latest_evidence_payload(primary: signal.evidence.summary)
      }.merge(pause_metadata)
    end

    def usage_limit_status(signal)
      retry_after = retry_after_for_usage_signal(signal)
      {
        provider: provider,
        label: provider_label,
        model: signal.model,
        state: "exhausted",
        open: true,
        usage_exhausted: true,
        retry_after: retry_after.iso8601,
        reason: signal.reason,
        message: usage_limit_message(signal, retry_after),
        usage: usage_snapshot,
        evidence: latest_evidence_payload(primary: usage_signal_summary(signal))
      }.merge(pause_metadata)
    end

    def model_unsupported_signal
      current_model_unsupported_evidence&.then { |evidence| ModelUnsupportedSignal.new(evidence: evidence) }
    end

    def current_model_unsupported_evidence
      model_unsupported_evidence_candidates.detect do |evidence|
        suppressed = if batch
          positive_evidence_after?(
            observed_at: evidence.observed_at,
            account_id: evidence.account_id,
            model: evidence.model
          )
        else
          ProviderAvailabilityEvidence.suppressed_by_positive_after?(
            user: user,
            provider: provider,
            observed_at: evidence.observed_at,
            account_id: evidence.account_id,
            model: evidence.model
          )
        end
        !suppressed
      end
    end

    def model_unsupported_evidence_candidates
      return batch_evidence(status: "model_unsupported", since: now - MODEL_UNSUPPORTED_WINDOW, unrepaired: true, limit: DISPLAY_EVIDENCE_SCAN_LIMIT) if batch

      @model_unsupported_evidence_candidates ||= ProviderAvailabilityEvidence
        .where(user: user, provider: provider, status: "model_unsupported")
        .then { |scope| evidence_account_scope(scope) }
        .unrepaired_for_circuit
        .where("observed_at >= ?", now - MODEL_UNSUPPORTED_WINDOW)
        .recent
        .limit(DISPLAY_EVIDENCE_SCAN_LIMIT)
        .to_a
    end

    def auth_error_signal
      current_auth_error_evidence&.then { |evidence| AuthErrorSignal.new(evidence: evidence) }
    end

    def current_auth_error_evidence
      auth_error_evidence_candidates.detect do |evidence|
        !superseded_by_credential_recovery?(evidence) && !auth_error_suppressed_by_positive_after?(evidence)
      end
    end

    def auth_error_evidence_candidates
      return batch_evidence(status: "auth_error", since: now - AUTH_ERROR_WINDOW, unrepaired: true, limit: DISPLAY_EVIDENCE_SCAN_LIMIT) if batch

      @auth_error_evidence_candidates ||= ProviderAvailabilityEvidence
        .where(user: user, provider: provider, status: "auth_error")
        .then { |scope| evidence_account_scope(scope) }
        .unrepaired_for_circuit
        .where("observed_at >= ?", now - AUTH_ERROR_WINDOW)
        .recent
        .limit(DISPLAY_EVIDENCE_SCAN_LIMIT)
        .to_a
    end

    def auth_error_suppressed_by_positive_after?(evidence)
      auth_positive_suppression_evidence.any? do |positive|
        account_matches?(positive, evidence.account_id) && positive.observed_at > evidence.observed_at
      end
    end

    def auth_positive_suppression_evidence
      @auth_positive_suppression_evidence ||= begin
        oldest_candidate_at = auth_error_evidence_candidates.filter_map(&:observed_at).min
        if oldest_candidate_at
          if batch
            batch.evidence_for(provider, provider_account: provider_account).select do |evidence|
              evidence.positive? && evidence.observed_at > oldest_candidate_at
            end.first(DISPLAY_EVIDENCE_SCAN_LIMIT)
          else
            ProviderAvailabilityEvidence
              .where(user: user, provider: provider)
              .then { |scope| evidence_account_scope(scope) }
              .positive
              .where("observed_at > ?", oldest_candidate_at)
              .recent
              .limit(DISPLAY_EVIDENCE_SCAN_LIMIT)
              .to_a
          end
        else
          []
        end
      end
    end

    def usage_limit_message(signal, retry_after)
      model_text = signal.model.present? ? " for #{signal.model}" : ""
      reset_text = retry_after ? " Usage is expected to reset after #{retry_after.to_fs(:db)}." : ""
      "#{provider_label} usage limit reached#{model_text}. This item uses #{provider_label} until usage resets.#{reset_text}"
    end

    def transient_message(circuit)
      retry_text = circuit.retry_after ? " Retry after #{circuit.retry_after.to_fs(:db)}." : ""
      "#{provider_label} appears temporarily unavailable.#{retry_text}"
    end

    def usage_limit_signal
      evidence = current_usage_limit_evidence
      if evidence
        return UsageLimitSignal.new(
          run: evidence.run,
          model: evidence.model,
          reason: usage_limit_reason_for_evidence(evidence),
          evidence: evidence
        )
      end

      usage_limit_failed_runs.filter_map do |run|
        next if run.run_failure_classification&.repaired_for_circuit?

        text = diagnostic_text(run)
        next unless usage_limit?(run, text)
        retry_after = ProviderQuotaReset.retry_after_for_run(run, now: now)
        next if retry_after && retry_after <= now
        model = ProviderUsageLimit.extract_model(text, run: run)
        observed_at = run.finished_at || run.updated_at || now
        next if agent_provider_class&.suppress_usage_limit_run?(run, model: model, observed_at: observed_at)
        # A failed Run is evidence of exhaustion only until a later positive
        # reading for the same account, as with recorded evidence. Without
        # this, one usage-limit failure with no reset time held the provider
        # for the full window while every usage probe since said it was fine.
        next if positive_evidence_after?(account_id: run.provider_account&.public_id, model: model, observed_at: observed_at)

        UsageLimitSignal.new(
          run: run,
          model: model,
          reason: "Provider usage limit exhausted.",
          evidence: nil
        )
      end.first
    end

    def current_usage_limit_evidence
      usage_limit_evidence_candidates
        .detect do |evidence|
          next false if false_positive_evidence?(evidence)
          next false if usage_evidence_reset_at(evidence)&.<= now

          !suppressed_by_positive_after?(evidence)
        end
    end

    def usage_limit_evidence_candidates
      return batch_evidence(status: "exhausted", since: now - ProviderCircuitBreaker::USAGE_LIMIT_WINDOW, unrepaired: true, limit: USAGE_LIMIT_EVIDENCE_SCAN_LIMIT) if batch

      @usage_limit_evidence_candidates ||= ProviderAvailabilityEvidence
        .where(user: user, provider: provider, status: "exhausted")
        .then { |scope| evidence_account_scope(scope) }
        .unrepaired_for_circuit
        .where("observed_at >= ?", now - ProviderCircuitBreaker::USAGE_LIMIT_WINDOW)
        .recent
        .limit(USAGE_LIMIT_EVIDENCE_SCAN_LIMIT)
        .to_a
    end

    def suppressed_by_positive_after?(evidence)
      positive_evidence_after?(account_id: evidence.account_id, model: evidence.model, observed_at: evidence.observed_at)
    end

    def positive_evidence_after?(account_id:, model:, observed_at:)
      positives = if batch
        batch.evidence_for(provider, provider_account: provider_account).select(&:positive?)
      else
        positive_suppression_evidence
      end

      if provider == "codex" && ProviderUsageLimit.suspicious_model?(model)
        return positives.any? do |positive|
          account_matches?(positive, account_id) && positive.observed_at > observed_at
        end
      end

      if agent_provider_class&.ignore_model_for_positive_evidence?(model)
        return positives.any? do |positive|
          account_matches?(positive, account_id) && positive.observed_at > observed_at
        end
      end

      normalized_model = model.to_s.strip.presence
      positives.any? do |positive|
        account_matches?(positive, account_id) &&
          model_matches?(positive, normalized_model) &&
          positive.observed_at > observed_at
      end
    end

    def positive_suppression_evidence
      @positive_suppression_evidence ||= begin
        oldest_candidate_at = [
          *usage_limit_evidence_candidates.filter_map(&:observed_at),
          *usage_limit_failed_runs.filter_map { |run| run.finished_at || run.updated_at }
        ].min
        if oldest_candidate_at
          if batch
            batch.evidence_for(provider, provider_account: provider_account).select do |evidence|
              evidence.positive? && evidence.observed_at > oldest_candidate_at
            end.first(USAGE_LIMIT_EVIDENCE_SCAN_LIMIT)
          else
            ProviderAvailabilityEvidence
              .where(user: user, provider: provider)
              .then { |scope| evidence_account_scope(scope) }
              .positive
              .where("observed_at > ?", oldest_candidate_at)
              .recent
              .limit(USAGE_LIMIT_EVIDENCE_SCAN_LIMIT)
              .to_a
          end
        else
          []
        end
      end
    end

    def account_matches?(evidence, account_id)
      account_id.blank? || evidence.account_id.blank? || evidence.account_id == account_id.to_s
    end

    def model_matches?(evidence, model)
      model.blank? || evidence.model.blank? || evidence.model == model
    end

    def false_positive_evidence?(evidence)
      agent_provider_class&.false_positive_evidence?(evidence) || false
    end

    def usage_limit_reason_for_evidence(evidence)
      source = evidence.source.to_s.humanize(capitalize: false)
      "Provider usage limit exhausted (#{source})."
    end

    def current_rate_limit_signal
      current_rate_limit_evidence&.then do |evidence|
        RateLimitSignal.new(
          run: evidence.run,
          reason: "Latest #{provider_label} invocation hit a rate limit.",
          evidence: evidence
        )
      end
    end

    def current_rate_limit_evidence
      candidates = if batch
        batch_evidence(status: "rate_limited", since: now - ProviderCircuitBreaker::WINDOW, unrepaired: true, limit: DISPLAY_EVIDENCE_SCAN_LIMIT)
      else
        ProviderAvailabilityEvidence
          .where(user: user, provider: provider, status: "rate_limited")
          .then { |scope| evidence_account_scope(scope) }
          .unrepaired_for_circuit
          .where("observed_at >= ?", now - ProviderCircuitBreaker::WINDOW)
          .recent
          .limit(DISPLAY_EVIDENCE_SCAN_LIMIT)
      end
      candidates.detect do |evidence|
        suppressed = if batch
          positive_evidence_after?(account_id: evidence.account_id, model: evidence.model, observed_at: evidence.observed_at)
        else
          ProviderAvailabilityEvidence.latest_positive_after?(
            user: user,
            provider: provider,
            account_id: evidence.account_id,
            model: evidence.model,
            observed_at: evidence.observed_at
          )
        end
        !suppressed
      end
    end

    def latest_provider_run_signal
      run = latest_terminal_provider_run
      return unless run&.failed?
      return if run.run_failure_classification&.repaired_for_circuit?

      return unless rate_limited?(run)

      RateLimitSignal.new(run: run, reason: "Latest #{provider_label} run hit a rate limit.", evidence: nil)
    end

    def latest_terminal_provider_run
      return batch.latest_terminal_run_for(provider, provider_account: provider_account) if batch

      run_id = self.class.latest_terminal_run_id(provider_run_scope)
      return unless run_id

      run = Run.select(:id, :state, :finished_at, :updated_at, :model).find_by(id: run_id)
      return run unless run&.failed?

      Run.includes(:run_diagnostic, :run_failure_classification).find(run.id)
    end

    def usage_limit_failed_runs
      return batch.usage_limit_runs_for(provider, provider_account: provider_account).first(50) if batch

      @usage_limit_failed_runs ||= provider_run_scope.left_outer_joins(:run_failure_classification)
         .select(:id, :job_id, :step_id, :user_id, :provider_account_id, :agent_provider, :state, :agent_outcome, :finished_at, :updated_at, :model, :artifacts)
         .includes(:run_diagnostic, :run_failure_classification, :step, :provider_account)
         .where(state: "failed")
         .where("runs.finished_at >= ?", now - ProviderCircuitBreaker::USAGE_LIMIT_WINDOW)
         .where(
           "runs.agent_outcome = ? OR run_failure_classifications.classification = ?",
           ProviderUsageLimit::OUTCOME,
           ProviderUsageLimit::CLASSIFICATION
         )
         .order(finished_at: :desc, updated_at: :desc)
         .limit(50)
         .to_a
    end

    def provider_run_scope
      scope = Run.where(user_id: user.id, agent_provider: provider)
      provider_account ? scope.where(provider_account_id: provider_account.id) : scope
    end

    def usage_limit?(run, text)
      return false if run.run_failure_classification&.repaired_for_circuit?
      return false if ProviderUsageLimit.inconclusive?(text)
      return true if run.agent_outcome.to_s == ProviderUsageLimit::OUTCOME
      return false unless ProviderUsageLimit.run_can_exhaust_provider?(run)

      run.run_failure_classification&.classification == ProviderUsageLimit::CLASSIFICATION
    end

    def rate_limited?(run)
      return true if ProviderRateLimitEvidence::OUTCOMES.include?(run.agent_outcome.to_s)
      if run.run_failure_classification&.classification == "rate_limited"
        return true if classified_from_rate_limited_log?(run)
      end

      false
    end

    def classified_from_rate_limited_log?(run)
      return false unless run.step.nil? || run.step&.agentic? == true

      Array(run.run_failure_classification&.classifier_inputs&.fetch("job_log_kinds", [])).include?("rate_limited")
    end

    def diagnostic_text(run)
      [
        run.agent_outcome,
        run.run_diagnostic&.error_class,
        run.run_diagnostic&.error_message
      ].compact.join(" ")
    end

    def usage_snapshot
      PerformanceLogging.phase("provider_availability.usage_snapshot", provider: provider) do
        snapshot = usage_snapshot_source
        evidence = latest_usage_evidence
        windows = usage_windows(snapshot, observed_at: evidence&.observed_at)
        status = usage_status(evidence)
        observed_at = usage_observed_at(evidence)
        remaining_percent = usage_remaining_percent(snapshot)
        return if windows.blank? && snapshot["remaining_percent"].blank? && status.blank? && evidence.blank?

        {
          status: status,
          observed_at: observed_at,
          remaining_percent: remaining_percent,
          windows: windows,
          evidence: evidence&.summary
        }.compact
      end
    end

    def latest_evidence_payload(primary: nil)
      PerformanceLogging.phase("provider_availability.latest_evidence_payload", provider: provider) do
        current = primary || latest_evidence&.summary
        return if current.blank? && latest_positive_evidence.blank? && latest_negative_evidence.blank?

        {
          current: current,
          latest_positive: evidence_summary_if_not_older_than(latest_positive_evidence, current),
          latest_negative: evidence_summary_if_not_older_than(latest_negative_evidence, current)
        }.compact
      end
    end

    def pause_metadata
      observed_at = agent_provider_class&.availability_evidence_observed_at(user: user, latest_evidence: latest_evidence)
      {
        pause_threshold_percent: user.provider_availability_pause_threshold_for(provider),
        pause_enabled: user.provider_availability_pause_enabled?(provider),
        override_active: user.provider_availability_overridden?(provider, provider_account: provider_account, evidence_observed_at: observed_at)
      }
    end

    def evidence_summary_if_not_older_than(evidence, current)
      return unless evidence
      current_time = parse_observed_at(current&.dig(:observed_at) || current&.dig("observed_at"))
      evidence.summary if current_time.blank? || evidence.observed_at >= current_time
    end

    def parse_observed_at(value)
      Time.zone.parse(value.to_s)
    rescue ArgumentError, TypeError
      nil
    end

    def usage_signal_summary(signal)
      return signal.evidence.summary if signal.evidence
      return unless signal.run

      observed_at = signal.run.finished_at || signal.run.updated_at
      {
        status: "exhausted",
        source: "failed_run",
        observed_at: observed_at&.iso8601,
        provider: provider,
        account_id: signal.run.provider_account&.public_id || agent_provider_class&.usage_signal_account_id(user),
        model: signal.model,
        run_id: signal.run.id,
        details: {
          agent_outcome: signal.run.agent_outcome,
          failure_classification: signal.run.run_failure_classification&.classification
        }.compact,
        repair: signal.run.run_failure_classification&.repair_summary
      }.compact
    end

    def latest_evidence
      @latest_evidence ||= latest_displayable_evidence(recent_display_evidence)
    end

    def latest_positive_evidence
      @latest_positive_evidence ||= recent_display_evidence.detect(&:positive?)
    end

    def latest_negative_evidence
      @latest_negative_evidence ||= latest_displayable_evidence(recent_display_evidence.select(&:negative?))
    end

    def latest_usage_evidence
      @latest_usage_evidence ||= latest_displayable_evidence(
        recent_display_evidence.select { |evidence| ProviderAvailabilityEvidence::PROBE_SOURCES.include?(evidence.source) }
      )
    end

    def recent_display_evidence
      return batch.evidence_for(provider, provider_account: provider_account).first(DISPLAY_EVIDENCE_SCAN_LIMIT) if batch

      @recent_display_evidence ||= ProviderAvailabilityEvidence
        .where(user: user, provider: provider)
        .then { |scope| evidence_account_scope(scope) }
        .recent
        .limit(DISPLAY_EVIDENCE_SCAN_LIMIT)
        .to_a
    end

    def batch_evidence(status:, since:, unrepaired:, limit:)
      batch.evidence_for(provider, provider_account: provider_account).select do |evidence|
        evidence.status == status && evidence.observed_at >= since && (!unrepaired || evidence.repair_status.nil?)
      end.first(limit)
    end

    def evidence_account_scope(scope)
      provider_account ? scope.where(account_id: provider_account.public_id) : scope
    end

    def latest_displayable_evidence(evidence_rows)
      evidence_rows.detect do |evidence|
        !false_positive_evidence?(evidence) &&
          !(evidence.status == "auth_error" &&
            (superseded_by_credential_recovery?(evidence) || auth_error_suppressed_by_positive_after?(evidence)))
      end
    end

    def superseded_by_credential_recovery?(evidence)
      evidence.superseded_by_credential_recovery?(
        recovered_credential_generation: recovered_credential_generations[evidence.account_id]
      )
    end

    def recovered_credential_generations
      @recovered_credential_generations ||= if provider_account
        { provider_account.public_id => provider_account.recovered_credential_generation }
      else
        user.provider_accounts
          .where(provider_key: provider)
          .pluck(:public_id, :recovered_credential_generation)
          .to_h
      end
    end

    def retry_after_for_usage_signal(signal)
      if signal.run
        return ProviderQuotaReset.retry_after_for_run(signal.run, now: now) ||
          (signal.run.finished_at || signal.run.updated_at || now) + ProviderCircuitBreaker::USAGE_LIMIT_OPEN_FOR
      end

      usage_evidence_reset_at(signal.evidence) ||
        (signal.evidence&.observed_at || now) + ProviderCircuitBreaker::USAGE_LIMIT_OPEN_FOR
    end

    def usage_evidence_reset_at(evidence)
      agent_provider_class&.evidence_reset_at(evidence)
    end

    def usage_snapshot_source
      if provider_account && !provider_account.default?
        return latest_usage_evidence&.details&.dig("snapshot") || {}
      end

      agent_provider_class&.usage_snapshot(user: user, evidence: latest_usage_evidence) || {}
    end

    def usage_status(evidence)
      agent_provider_class&.usage_status(user: user, evidence: evidence)
    end

    def usage_observed_at(evidence)
      agent_provider_class&.usage_observed_at(user: user, evidence: evidence)
    end

    def usage_remaining_percent(snapshot)
      return snapshot["remaining_percent"] if snapshot["remaining_percent"].present?

      used_percentages = [ snapshot["session_pct"], snapshot["weekly_pct"] ].compact
      return if used_percentages.blank?

      (100.0 - used_percentages.max.to_f).clamp(0.0, 100.0).round(1)
    end

    def usage_windows(snapshot, observed_at: nil)
      agent_provider_class&.usage_windows(snapshot, observed_at: observed_at, now: now) || {}
    end

    def provider_label
      App::Presentation.agent_provider_label(provider)
    end

    def agent_provider_class
      @agent_provider_class ||= AgentProviders.for(provider)
    rescue AgentProviders::ConfigurationError
      nil
    end
  end
end
