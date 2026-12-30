module Repairs
  # A choice is rebuilt from the failed Run at confirmation and under the
  # retry lock. No provider credentials or caller-supplied Run attributes
  # travel through a confirmation card.
  class AgentRetry
    BUDGET = %w[agent_max_turns muse_rules_context_too_large provider_prompt_too_long].freeze
    AUTH = %w[provider_auth_expired provider_auth_or_config].freeze
    Choice = Data.define(:operation, :source, :provider, :account, :model, :effort, :turns) do
      def identity
        Digest::SHA256.hexdigest(JSON.generate([ operation, source.id, provider, account&.id,
          account&.credential_generation, model, effort, turns ]))
      end

      # Registration and claim hold the same lineage until commit. The
      # offer can come from a repeatable-read snapshot taken before the
      # lock, so read both the latest attempt and its probe id for update.
      def locked_probe_source
        step = Lineage.lock!(source.step)
        return unless step.workflow.failed? && step.failed?

        latest = step.runs.lock.reorder(created_at: :desc, id: :desc).first
        latest if latest == source && latest.failed?
      end

      def attributes
        { agent_provider: provider, provider_account: account, model:, effort_level: effort,
          artifacts: { "operator_retry" => { "source_run_id" => source.id, "operation" => operation,
            "max_turns" => turns }.compact } }
      end

      def presentation
        label = I18n.t("repairs.#{operation}", provider:, turns:)
        if operation == "recheck_external" && (probe_id = source.artifacts.to_h["retry_probe_id"])
          probe = ProviderProbe.find_by(id: probe_id, user_id: source.user_id)
          if probe&.completed? && probe.result_code != "passed"
            label = I18n.t("repairs.probe_failed", code: probe.result_code, label:)
          end
        end
        { "choice" => identity, "operation" => operation, "provider" => provider, "max_turns" => turns,
          "label" => label }.compact
      end
    end

    def initialize(step)
      @step = step
    end

    AUTOMATIC_SWITCH = (BUDGET + %w[provider_usage_limit rate_limited provider_transient]).freeze

    def choices
      return [] unless step && run && (BUDGET + AUTH).include?(code)

      routed_choices
    end

    def automatic_switch(source)
      return unless run == source && AUTOMATIC_SWITCH.include?(source.run_failure_classification&.classification)
      return if job.no_change_needed? || job.runaway_protection.present? || job.closed?
      return if step.workflow.workspace_lifecycle_state == "storage_lost" || step.workflow.artifact("pending_source_retry").present?
      return if AutoRetryAttempt.branch_rewritten_since?(job, source)
      return unless step.workflow.retry_available? && RetryFailedStepEnqueuer.failed_step_for(step.workflow) == step
      return unless RetryFailedStepEnqueuer.operator_resumable?(step.workflow, step)

      routed_choices(alternates_only: true).find { |choice| choice.operation == "switch_provider" }
    end

    private

    def routed_choices(alternates_only: false)
      return [] unless step.failed? && !step.details.to_h["panel_member"]
      return [] unless run.failed?
      return [] unless step.agentic? && run.user_id == job.effective_owner_id
      return [] if run.user_id != job.user_id && !run.provider_account_id
      return [] if step.workflow.provider_routing_holds.active.exists?
      return [] if Step::Kind.fetch(step.kind).reviewer_target_required

      resolution = ProviderRouting::Resolver.resolve(job:, task_key: step.kind,
        trigger: StepDispatcher.provider_invocation_for(step), workflow_trigger_kind: step.workflow.trigger_kind)
      return [] if resolution.held? || resolution.panel?

      candidates = resolution.candidates
      providers = candidates.map(&:provider).uniq
      @accounts = user.provider_accounts.where(provider_key: providers).in_position_order.group_by(&:provider_key)
      routed = candidates.filter_map { |candidate| account_for(candidate) }
      routed << run.provider_account if run.provider_account
      @batch = App::ProviderAvailability::Batch.new(user:, providers:, now: Time.current,
        accounts: routed.uniq.group_by(&:provider_key))
      @statuses = {}
      options = {}
      candidates.each do |candidate|
        next if candidate.provider == run.agent_provider || candidate.reviewer_target.present?
        next if options.key?(candidate.provider)

        account = account_for(candidate)
        next if candidate.account_id.present? && !account
        next unless usable?(candidate.provider, account)

        options[candidate.provider] = Choice.new("switch_provider", run, candidate.provider, account, candidate.model, candidate.effort_level, nil)
      end
      options = options.values
      return options if alternates_only

      current = current_choice if candidates.any? { |candidate| matches_source?(candidate) }
      options.unshift(current) if current
      options
    rescue AgentProviders::ConfigurationError, ReviewerTargets::TargetRequired
      []
    end

    attr_reader :step

    def run = @run ||= step.latest_run
    def job = step.workflow.job
    def user = run.user

    def code
      run.run_diagnostic&.problem_code.presence || Steps::Base::AGENT_RESULT_PROBLEM_CODES[run.agent_outcome] ||
        run.run_failure_classification&.classification || (step.details.to_h["failure_code"] unless step.runs.where.not(id: run.id).exists?)
    end

    def matches_source?(candidate)
      candidate.provider == run.agent_provider && candidate.reviewer_target.blank? &&
        (candidate.account_id.blank? || candidate.account_id == run.provider_account&.public_id)
    end

    def account_for(candidate)
      @accounts[candidate.provider]&.find do |account|
        account.enabled? && (candidate.account_id.blank? || account.public_id == candidate.account_id)
      end
    end

    def usable?(provider, account, probe: false)
      adapter = AgentProviders.for(provider)
      if account
        return false unless account.enabled? && account.user_id == user.id && account.provider_key == provider
        return false unless adapter.configured_for_account?(account, user:)
      else
        return false if user.id != job.user_id || @accounts.key?(provider)
        return false unless adapter.configured_for_user?(user)
      end
      return false if user.provider_availability_overridden?(provider, provider_account: account)
      key = [ provider, account&.id ]
      status = @statuses.fetch(key) do
        @statuses[key] = App::ProviderAvailability.for_user(user, provider, provider_account: account,
          cached: false, resolve_default_account: false, batch: @batch)
      end
      return false unless status
      return false if status[:usage_exhausted] || %w[rate_limited exhausted model_unsupported].include?(status[:state])
      return true if probe && status[:state] == "auth_error"

      !status[:open] && !%w[auth_error open].include?(status[:state])
    end

    def current_choice
      provider = run.agent_provider
      account = run.provider_account || @accounts[provider]&.find(&:enabled?)
      probe = AUTH.include?(code)
      return unless usable?(provider, account, probe:)
      if probe
        return Choice.new("recheck_external", run, provider, account, run.model, run.effort_level, nil)
      end
      return unless code == "agent_max_turns"

      previous = run.artifacts.to_h["exhausted_turn_budget"] || run.agent_turns.presence || user.agent_max_turns
      return unless previous.positive? && previous < User::AGENT_MAX_TURNS_RANGE.max

      turns = [ previous * 2, User::AGENT_MAX_TURNS_RANGE.max ].min
      Choice.new("increase_budget", run, provider, account, run.model, run.effort_level, turns)
    end
  end
end
