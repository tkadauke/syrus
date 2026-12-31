class ProviderAvailabilityPause
  RECHECK_INTERVAL = 10.minutes

  # `scope` says what a failover applies to. "workflow": the Workflow has
  # not started, so the failover re-pins its provider. "step": it applies to
  # one Step only -- a step-specific routing rule, or a started Workflow whose
  # next agentic Step routing sends to another provider -- and the Workflow's
  # own provider stays as it is.
  Decision = Data.define(:pause, :reason, :provider, :threshold_percent, :remaining_percent, :retry_at, :availability, :failover, :scope) do
    def initialize(pause:, reason:, provider:, threshold_percent:, remaining_percent:, retry_at:, availability:, failover:, scope: "workflow")
      super
    end

    def pause? = pause
    def failover? = failover&.failover? == true
    def workflow_failover? = failover? && scope != "step"
    def step_failover_candidate = (failover.candidate if failover? && scope == "step")

    def details
      usage = availability&.dig(:usage) || {}
      {
        "action" => "delay_until",
        "reason" => reason,
        "provider" => provider,
        "threshold_percent" => threshold_percent,
        "remaining_percent" => remaining_percent,
        "retry_at" => retry_at&.iso8601,
        "message" => availability&.dig(:message),
        "availability_state" => availability&.dig(:state) || availability&.dig("state"),
        "usage_status" => usage[:status] || usage["status"],
        "observed_at" => usage[:observed_at] || usage["observed_at"],
        "reset_at" => reset_at&.iso8601,
        "provider_failover_decision" => failover&.artifact
      }.compact
    end

    def reset_at
      usage = availability&.dig(:usage) || {}
      ProviderRouting::UsageWindows.earliest_reset_at(usage)
    end
  end

  # Whether a provider pause may hold `step`. The pause protects the provider's
  # remaining usage, so it holds the start of a Workflow (whose steps will
  # need the agent) and every agentic step. A non-agentic step of a Workflow
  # that has already started spends none of that usage: holding it only stalls
  # work that could finish without the agent. A merge train's `grader_collect`
  # sat queued for a day behind a low-usage pause that way, after every grader
  # had finished, and the landing lane with it. The next agentic step is still
  # held when the Workflow gets there.
  #
  # Unknown step kinds (a disabled plugin's, say) stay held: fail closed.
  def self.gates_step?(step, workflow: step&.workflow)
    return true if step.nil? || workflow.nil?
    return true if Step::Kind.fetch(step.kind).agentic

    !workflow.runs.exists?
  rescue ArgumentError
    true
  end

  # The decision for starting `step`, resolved the way the dispatcher
  # resolves the Step's provider: a step-specific routing rule decides by the
  # Step's own kind, anything else by the Workflow's trigger kind. Passing
  # the Step also lets a started Workflow's agentic Step fail over to the
  # provider routing would pick for it (see #routed_step_failover), so the
  # pause holds only work that would really spend the unavailable provider.
  def self.for_step(step, workflow: step.workflow, candidate: nil, now: Time.current)
    step_specific = StepDispatcher.step_specific_provider_task_key?(step, workflow)
    call(
      workflow: workflow,
      now: now,
      task_key: step_specific ? step.kind : workflow.trigger_kind,
      trigger: step_specific ? StepDispatcher.provider_invocation_for(step) : nil,
      workflow_trigger_kind: workflow.trigger_kind,
      candidate: candidate || panel_member_candidate(step),
      step: step
    )
  end

  # A review panel member runs on the provider its panel assigned it, not the
  # Workflow's (StepDispatcher.run_provider_candidate_for), so that provider is
  # the one whose usage it would spend.
  def self.panel_member_candidate(step)
    details = step.details.to_h
    return unless details["panel_member"] && details["provider"].present?

    ProviderRouting::AvailabilitySelector.candidate(
      provider: details["provider"], model: details["model"],
      effort_level: details["effort_level"], account_id: details["account_id"]
    )
  end
  private_class_method :panel_member_candidate

  # Whether a provider pause holds `step`: it gates the Step, and routing has
  # no available provider to send it to instead. A provider_availability
  # block is a deliberate wait only for a Step this answers true for. A
  # provider that simply recovered is left to the provider admission wakeup,
  # as before; this only releases Steps the pause never should have held.
  # Fails closed.
  def self.holds_step?(step, workflow: step&.workflow)
    return true if step.nil? || workflow.nil?
    return false unless gates_step?(step, workflow: workflow)

    decision = for_step(step, workflow: workflow)
    decision.pause? || !decision.failover?
  rescue StandardError => e
    Rails.logger.warn("[ProviderAvailabilityPause] holds_step? failed for step #{step&.id}: #{e.class}: #{e.message}")
    true
  end

  def self.call(workflow:, now: Time.current, task_key: nil, trigger: nil, workflow_trigger_kind: nil, candidate: nil, step: nil)
    new(workflow: workflow, now: now, task_key: task_key, trigger: trigger, workflow_trigger_kind: workflow_trigger_kind, candidate: candidate, step: step).call
  end

  def initialize(workflow:, now: Time.current, task_key: nil, trigger: nil, workflow_trigger_kind: nil, candidate: nil, step: nil)
    @workflow = workflow
    @now = now
    @task_key = task_key || workflow.trigger_kind
    @trigger = trigger
    @workflow_trigger_kind = workflow_trigger_kind || workflow.trigger_kind
    @candidate = candidate
    @step = step
  end

  # Basic availability (actively exhausted/rate-limited/erroring/open) always
  # applies here, regardless of whether the user has opted into proactive
  # threshold-based pausing for this provider or a ProviderRoutingRule is
  # configured -- a provider that is provably broken right now must never
  # admit a Run into it. `low_usage?` is the one check that stays behind the
  # opt-in `provider_availability_pause_enabled?` setting (checked inside
  # `low_usage?` itself), since it's the more aggressive proactive pause
  # (pausing *before* a provider is actually broken).
  def call
    return admit unless provider.present?

    refresh_stale_usage
    account = selected_provider_account
    availability = if account
      App::ProviderAvailability.for_user(user, provider, provider_account: account, now: now)
    else
      App::ProviderAvailability.for_user(user, provider, now: now)
    end
    return admit if overridden?(availability)
    return decide_unavailable("provider_usage_exhausted", availability) if usage_exhausted?(availability)
    return decide_unavailable("provider_usage_low", availability) if low_usage?(availability)
    return decide_unavailable("provider_rate_limited", availability) if rate_limited?(availability)
    return decide_unavailable("provider_auth_error", availability) if auth_error?(availability)
    return decide_unavailable("provider_unavailable", availability) if open?(availability)

    admit
  end

  private

  attr_reader :workflow, :now, :task_key, :trigger, :workflow_trigger_kind, :candidate, :step

  def user = workflow.user
  def provider = current_candidate.provider
  def current_candidate
    @current_candidate ||= candidate || ProviderRouting::AvailabilitySelector.candidate(
      provider: workflow.agent_provider.presence || workflow.job.workflow_agent_provider,
      model: workflow.model,
      effort_level: workflow.effort_level,
      account_id: workflow.provider_account&.public_id
    )
  end

  def admit
    Decision.new(
      pause: false,
      reason: nil,
      provider: provider,
      threshold_percent: threshold,
      remaining_percent: nil,
      retry_at: nil,
      availability: nil,
      failover: nil
    )
  end

  def pause(reason, availability, failover: nil)
    Decision.new(
      pause: true,
      reason: reason,
      provider: provider,
      threshold_percent: threshold,
      remaining_percent: remaining_percent(availability),
      retry_at: retry_at(availability),
      availability: availability,
      failover: failover
    )
  end

  def decide_unavailable(reason, availability)
    if workflow_started? && task_key.to_s == workflow.trigger_kind.to_s
      return routed_step_failover(reason, availability) || pause(reason, availability)
    end
    return pause(reason, availability) unless ProviderRouting::Resolver.rule_configured?(
      job: workflow.job,
      task_key: task_key,
      trigger: trigger,
      workflow_trigger_kind: workflow_trigger_kind
    )

    failover = begin
      ProviderRouting::AvailabilitySelector.call(
        job: workflow.job,
        task_key: task_key,
        trigger: trigger,
        workflow_trigger_kind: workflow_trigger_kind,
        original_candidate: current_candidate,
        reason: reason,
        availability: availability,
        now: now,
        workflow: workflow
      )
    rescue ProviderRouting::Resolver::PanelResolutionRequired
      # A panel route names each member's provider and no single fallback,
      # so the member waits for its own provider (see #routed_step_failover).
      # Raising here killed the dispatcher's handoff and left the member
      # queued with no Run.
      return pause(reason, availability)
    end
    return Decision.new(
      pause: false,
      reason: reason,
      provider: provider,
      threshold_percent: threshold,
      remaining_percent: remaining_percent(availability),
      retry_at: nil,
      availability: availability,
      failover: failover,
      scope: failover_scope
    ) if failover.failover?

    pause(reason, availability, failover: failover)
  end

  # A started Workflow keeps its provider: its later Steps are not re-routed
  # wholesale. But a Step that starts a fresh agent session does not have to
  # spend that provider either. When the Workflow's provider is unavailable
  # and the owner's routing rules for this Step (default rules included) name
  # an available fallback -- say "Claude first while Codex is under 25%" --
  # the Step runs there, the way it would have been routed at the start. The
  # pause holds only when routing has nowhere else to send it: no rule, a
  # single-provider route, every candidate unavailable, an explicit provider
  # choice, or a hold.
  def routed_step_failover(reason, availability)
    return nil unless step && agentic_step?
    return nil if workflow.artifact("agent_provider_selection") == "explicit"

    step_trigger = StepDispatcher.provider_invocation_for(step)
    return nil unless ProviderRouting::Resolver.rule_configured?(
      job: workflow.job,
      task_key: step.kind,
      trigger: step_trigger,
      workflow_trigger_kind: workflow_trigger_kind
    )

    selection = ProviderRouting::AvailabilitySelector.call(
      job: workflow.job,
      task_key: step.kind,
      trigger: step_trigger,
      workflow_trigger_kind: workflow_trigger_kind,
      original_candidate: current_candidate,
      reason: reason,
      availability: availability,
      now: now,
      released_hold_rule_ids: workflow.artifact("released_provider_routing_hold_rule_ids"),
      workflow: workflow
    )
    return nil if selection.held? || selection.exhausted? || !selection.failover?

    Decision.new(
      pause: false,
      reason: reason,
      provider: provider,
      threshold_percent: threshold,
      remaining_percent: remaining_percent(availability),
      retry_at: nil,
      availability: availability,
      failover: selection,
      scope: "step"
    )
  rescue ProviderRouting::Resolver::PanelResolutionRequired, ReviewerTargets::TargetRequired
    nil
  end

  def agentic_step?
    Step::Kind.fetch(step.kind).agentic
  rescue ArgumentError
    false
  end

  def failover_scope
    step && task_key.to_s != workflow.trigger_kind.to_s ? "step" : "workflow"
  end

  def workflow_started?
    workflow.runs.exists?
  end

  def threshold
    user.provider_availability_pause_threshold_for(provider)
  end

  def refresh_stale_usage
    AgentProviders.for(provider).refresh_stale_usage!(
      user: user,
      provider_account: selected_provider_account,
      now: now
    )
  rescue AgentProviders::ConfigurationError
    nil
  end

  def selected_provider_account
    workflow.provider_account if workflow.agent_provider == provider
  end

  def usage_exhausted?(availability)
    availability&.dig(:usage_exhausted) == true || availability&.dig(:state).to_s == "exhausted"
  end

  def low_usage?(availability)
    return false unless user.provider_availability_pause_enabled?(provider)

    remaining = remaining_percent(availability)
    remaining.present? && remaining < threshold
  end

  def rate_limited?(availability)
    availability&.dig(:state).to_s == "rate_limited" || availability&.dig("state").to_s == "rate_limited"
  end

  def auth_error?(availability)
    availability&.dig(:state).to_s == "auth_error" || availability&.dig("state").to_s == "auth_error"
  end

  def open?(availability)
    availability&.dig(:open) == true || availability&.dig("open") == true ||
      availability&.dig(:state).to_s == "open" || availability&.dig("state").to_s == "open"
  end

  def remaining_percent(availability)
    value = availability&.dig(:usage, :remaining_percent) || availability&.dig("usage", "remaining_percent")
    return if value.blank?

    Float(value)
  rescue ArgumentError, TypeError
    nil
  end

  def retry_at(availability)
    reset = parse_time(
      availability&.dig(:retry_after) ||
        availability&.dig("retry_after") ||
        earliest_reset_at(availability)
    )
    return reset if reset&.future?

    now + RECHECK_INTERVAL
  end

  def earliest_reset_at(availability)
    usage = availability&.dig(:usage) || availability&.dig("usage") || {}
    ProviderRouting::UsageWindows.earliest_reset_at(usage)
  end

  def overridden?(availability)
    user.provider_availability_overridden?(
      provider,
      provider_account: selected_provider_account,
      evidence_observed_at: evidence_observed_at(availability)
    )
  end

  def evidence_observed_at(availability)
    parse_time(
      availability&.dig(:evidence, :current, :observed_at) ||
        availability&.dig("evidence", "current", "observed_at") ||
        availability&.dig(:usage, :observed_at) ||
        availability&.dig("usage", "observed_at")
    )
  end

  def parse_time(value)
    return value if value.is_a?(Time)

    Time.zone.parse(value.to_s)
  rescue ArgumentError, TypeError
    nil
  end
end
