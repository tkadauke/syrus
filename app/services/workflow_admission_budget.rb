class WorkflowAdmissionBudget
  Decision = Data.define(:action, :reason, :pressure, :delay_until, :override, :details) do
    def admit?
      action.in?(%w[admit_now admit_low_risk_only])
    end

    def requires_override?
      action == "requires_override"
    end

    def delay?
      action == "delay_until"
    end

    def artifact
      {
        "action" => action,
        "reason" => reason,
        "pressure" => pressure,
        "delay_until" => delay_until&.iso8601,
        "override" => override,
        "details" => details
      }.compact
    end
  end

  ACTIONS = %w[admit_now delay_until admit_low_risk_only requires_override].freeze
  SOFT_DELAY = 10.minutes
  HOST_SAMPLE_WINDOW = 2.minutes
  ACTIVE_WORKFLOW_WINDOW = 90.minutes
  # Retained for the decision record only. As a *gate* it was never reachable
  # on its own -- it fired only alongside a predicted-cost signal, so the value
  # 2 was never tested against reality. Making it unconditional would have
  # capped a repository at two concurrent workflows; production routinely runs
  # 16-25. Agent capacity is capped per provider subscription
  # (Admission::AgentSlotQueue), and host capacity
  # is now measured rather than rationed per repository.
  MAX_REPOSITORY_ACTIVE_WORKFLOWS = 2
  HIGH_COST_SECONDS = 20.minutes.to_i
  LOW_RISK_SECONDS = 8.minutes.to_i
  LOW_RISK_PRESSURE = 35.0
  CPU_BUDGET = 100.0
  IO_BUDGET = 100.0
  MEMORY_BUDGET = 92.0
  HARD_MEMORY_USED_PERCENT = 96.0
  HARD_DATA_ROOT_USED_PERCENT = 96.0
  SOFT_HOST_PRESSURE = 85.0

  # Each pod decides for the work it dispatches, so this uses the shared
  # cluster sink rather than exposing only the recorder process's share.
  def self.declare_metrics!
    Syrus::Metrics.declare do
      counter :admission_decisions_total, tags: %i[decision reason], cluster: true,
              comment: "Workflow- and host-level admission decisions, tagged by the action taken and the reason " \
                       "(GLOBAL -- aggregate replicas with max, not sum)"
    end
  end
  declare_metrics!

  def self.call(...) = new(...).call

  def initialize(workflow:, step: nil, now: Time.current)
    @workflow = workflow
    @step = step
    @job = workflow.job
    @repository = @job.repository
    @now = now
  end

  def call
    return admit("non_admitted_queue") unless admission_controlled_workflow?

    candidate = predicted_candidate_pressure
    active = active_workflow_pressure
    pressure = pressure_payload(candidate:, active:)
    hard_reason = hard_host_pressure_reason

    if hard_reason
      return decision("requires_override", hard_reason, pressure, details: details_payload(candidate, active, decision_basis: "ambient_pressure"))
    end

    unless AdmissionControl.enabled?
      return admission_control_disabled(candidate, active, pressure)
    end

    if urgent? && pressure_detected?(pressure)
      return urgent_override("urgent_priority_override", pressure)
    end

    if landing_capacity_reserved_for_queue?
      return delay("landing_queue_capacity_reserved", pressure, details: details_payload(candidate, active, decision_basis: "landing_queue_capacity_reserved"))
    end

    if in_flight_limit_reached?
      return delay("in_flight_workflow_limit", pressure, details: details_payload(candidate, active, decision_basis: "in_flight_workflow_limit"))
    end

    # Anti-stall backstop: keep at least one unit of work moving per healthy
    # worker even when the gate below says no. It used to carry 88% of all
    # admissions, which was the predictive gates refusing everything rather
    # than the floor doing its job; against a measured gate it should be rare.
    if minimum_progress_floor_available?
      floor_reason = minimum_progress_floor_reason(candidate, active, pressure)
      return minimum_progress_floor_admit(floor_reason, candidate, active, pressure) if floor_reason
    end

    # The one capacity question worth asking, and it is answered by measuring
    # rather than predicting: is the worker pool broadly busy *right now*?
    # A single unhealthy worker/storage key is recorded as localized pressure
    # so operators can repair that host without making the whole pool look
    # saturated. Per-host RunHostAdmission still prevents a critical worker
    # from starting compute work it happens to claim.
    if broad_soft_host_pressure? && !urgent?
      return delay("worker_host_pressure_high", pressure, details: details_payload(candidate, active, decision_basis: "measured_host_pressure"))
    end

    admit("within_budget", pressure)
  end

  private

  attr_reader :workflow, :job, :repository, :now, :step

  def admission_controlled_workflow?
    queue_name.in?(%i[runs merges]) && !workflow.infrastructure_workflow?
  end

  def queue_name
    Workflow::TriggerKind.template_for(workflow.trigger_kind).queue_name
  rescue ArgumentError
    :runs
  end

  def urgent?
    job.priority == "urgent"
  end

  def medium_or_lower?
    %w[medium low].include?(job.priority.to_s)
  end

  def predicted_candidate_pressure
    step ? predicted_pressure_for_step(step) : predicted_pressure_for(workflow)
  end

  def predicted_pressure_for(candidate_workflow, remaining_only: false)
    step_kinds = step_kinds_for(candidate_workflow, remaining_only:)
    pressure_from_profiles(step_kinds, profiles_for(candidate_workflow, step_kinds:))
  end

  def predicted_pressure_for_step(candidate_step)
    step_kinds = [ candidate_step.kind ]
    pressure_from_profiles(step_kinds, profiles_for_step(candidate_step))
  end

  # Duration sums across steps -- that is genuinely how long the whole workflow
  # will take, and it is what `high_cost?` should judge.
  #
  # Pressure does not. A workflow runs its steps SEQUENTIALLY, so at any instant
  # it contributes the load of exactly one of them; summing thirteen steps'
  # CPU percentages describes a state that never exists. This used to produce
  # ~480 "cpu_pressure" for a single workflow, which then got summed again
  # across active workflows into ~9,100 and compared against a budget of 100 --
  # so `over_budget?` was true whenever anything at all was running, and 88% of
  # admissions only got through on the minimum-progress floor.
  #
  # `memory_used_percent` already used max here, which is why memory never
  # tripped the budget while CPU and IO always did.
  def pressure_from_profiles(step_kinds, profiles)
    predictions = predictions_for(step_kinds, profiles)
    duration = predictions.sum { |prediction| prediction.fetch(:duration_seconds).to_f }
    cpu = predictions.map { |prediction| prediction.fetch(:cpu_pressure).to_f }.max || 0.0
    io = predictions.map { |prediction| prediction.fetch(:io_pressure).to_f }.max || 0.0
    memory = predictions.map { |prediction| prediction.fetch(:memory_used_percent).to_f }.max || 0.0
    process_predictions = predictions.select { |prediction| prediction.fetch(:prediction_source) == "command_attributed" }
    process_duration = process_predictions.sum { |prediction| prediction.fetch(:process_attributed_duration_seconds).to_f }
    process_cpu_percent = process_predictions.sum { |prediction| prediction.fetch(:process_attributed_cpu_percent).to_f }
    process_memory_bytes = process_predictions.filter_map { |prediction| prediction.fetch(:process_attributed_memory_bytes) }.max
    process_io_bytes = process_predictions.filter_map { |prediction| prediction.fetch(:process_attributed_io_bytes) }.sum
    prediction_sources = predictions.map { |prediction| prediction.fetch(:prediction_source) }.tally
    source_contributions = prediction_source_contributions(predictions)
    primary_source = primary_prediction_source(prediction_sources, source_contributions)
    fallback_reasons = predictions.filter_map { |prediction| prediction.fetch(:fallback_reason) }.uniq
    attribution_confidence_levels = predictions.map { |prediction| prediction.fetch(:attribution_confidence_level) }.uniq

    {
      "duration_seconds" => duration.round,
      "cpu_pressure" => cpu.round(1),
      "io_pressure" => io.round(1),
      "memory_used_percent" => memory.round(1),
      "predicted_command_cost" => {
        "duration_seconds" => duration.round,
        "cpu_pressure" => cpu.round(1),
        "io_pressure" => io.round(1),
        "memory_used_percent" => memory.round(1),
        "source" => primary_source,
        "confidence" => prediction_confidence(primary_source)
      },
      "process_attributed_cost" => {
        "duration_seconds" => process_duration.round,
        "cpu_percent" => process_cpu_percent.round(1),
        "memory_bytes" => process_memory_bytes,
        "io_bytes" => process_io_bytes.positive? ? process_io_bytes : nil
      }.compact,
      "prediction_sources" => prediction_sources,
      "prediction_source_contributions" => source_contributions,
      "primary_prediction_source" => primary_source,
      "attribution_confidence_levels" => attribution_confidence_levels,
      "fallback_reasons" => fallback_reasons,
      "confidence_levels" => predictions.map { |prediction| prediction.fetch(:confidence_level) }.uniq,
      "profile_count" => profiles.size,
      "missing_profile_count" => missing_profile_count(predictions),
      "attributed_profile_count" => predictions.count { |prediction| prediction.fetch(:prediction_source) == "command_attributed" },
      "step_kinds" => step_kinds.uniq,
      "high_cost" => duration >= HIGH_COST_SECONDS || cpu >= CPU_BUDGET || io >= IO_BUDGET || memory >= MEMORY_BUDGET
    }
  end

  def prediction_source_contributions(predictions)
    predictions.group_by { |prediction| prediction.fetch(:prediction_source) }.transform_values do |items|
      {
        "duration_seconds" => items.sum { |prediction| prediction.fetch(:duration_seconds).to_f }.round,
        "cpu_pressure" => items.sum { |prediction| prediction.fetch(:cpu_pressure).to_f }.round(1),
        "io_pressure" => items.sum { |prediction| prediction.fetch(:io_pressure).to_f }.round(1),
        "memory_used_percent" => (items.map { |prediction| prediction.fetch(:memory_used_percent).to_f }.max || 0.0).round(1),
        "step_count" => items.size
      }
    end
  end

  def primary_prediction_source(sources, source_contributions = nil)
    driver_source = source_contributions && prediction_driver_source(source_contributions)
    return driver_source if driver_source
    return "command_attributed" if sources.key?("command_attributed")
    return "host_correlated" if sources.key?("host_correlated")

    "defaults_only"
  end

  def prediction_driver_source(source_contributions)
    ranked = source_contributions.max_by do |_source, totals|
      [
        totals.fetch("cpu_pressure").to_f >= CPU_BUDGET ? 1 : 0,
        totals.fetch("io_pressure").to_f >= IO_BUDGET ? 1 : 0,
        totals.fetch("memory_used_percent").to_f >= MEMORY_BUDGET ? 1 : 0,
        totals.fetch("duration_seconds").to_f >= HIGH_COST_SECONDS ? 1 : 0,
        totals.fetch("cpu_pressure").to_f,
        totals.fetch("io_pressure").to_f,
        totals.fetch("memory_used_percent").to_f,
        totals.fetch("duration_seconds").to_f
      ]
    end

    ranked&.first
  end

  def prediction_confidence(source)
    PredictionSource.for(source).confidence
  end

  def missing_profile_count(predictions)
    predictions.count do |prediction|
      prediction.fetch(:prediction_source) == "defaults_only" && prediction.fetch(:sample_count).zero?
    end
  end

  def step_kinds_for(candidate_workflow, remaining_only:)
    scope = candidate_workflow.steps.order(:position)
    scope = scope.active if remaining_only
    scope.pluck(:kind)
  end

  def profiles_for(candidate_workflow, step_kinds:)
    base = profile_scope_for(candidate_workflow)
    profile_keys = step_kinds.flat_map { |step_kind| resource_profile_lookup_groups_for_kind(step_kind).flatten(1) }
    profiles_matching_keys(base, profile_keys)
  end

  def profiles_for_step(candidate_step)
    base = profile_scope_for(workflow)
    profile_keys = resource_profile_lookup_groups_for_step(candidate_step).flatten(1)
    profiles_matching_keys(base, profile_keys)
  end

  def profiles_matching_keys(base, profile_keys)
    step_kinds = profile_keys.map(&:first).uniq
    base.where(step_kind: step_kinds).to_a.select do |profile|
      profile_keys.any? do |step_kind, grader_name|
        profile.step_kind == step_kind && (grader_name.nil? || profile.grader_name.to_s == grader_name)
      end
    end
  end

  def resource_profile_lookup_groups_for_kind(step_kind)
    Step::Kind.fetch(step_kind).resource_profile_lookup_groups_for
  rescue ArgumentError
    [ [ [ step_kind, "" ] ] ]
  end

  def resource_profile_lookup_groups_for_step(candidate_step)
    Step::Kind.fetch(candidate_step.kind).resource_profile_lookup_groups_for(candidate_step)
  rescue ArgumentError
    [ [ [ candidate_step.kind, "" ] ] ]
  end

  def profile_scope_for(candidate_workflow)
    candidate_job = candidate_workflow.job
    WorkflowStepResourceProfile.where(
      repository: candidate_job.repository,
      agent_provider: candidate_workflow.agent_provider,
      trigger_kind: candidate_workflow.trigger_kind,
      job_kind: candidate_job.kind.to_s
    )
  end

  def predictions_for(step_kinds, profiles)
    matched_profile_ids = []
    step_predictions = step_kinds.flat_map do |step_kind|
      matching = matching_profiles_for_lookup_groups(
        profiles,
        resource_profile_lookup_groups_for_kind(step_kind)
      )
      matching.each { |profile| matched_profile_ids << profile.id }
      matching = [ missing_profile_prediction(step_kind) ] if matching.empty?
      matching.map { |profile| profile.respond_to?(:conservative_prediction) ? profile.conservative_prediction : profile }
    end
    extra_dynamic_predictions = profiles
      .reject { |profile| step_kinds.include?(profile.step_kind) || matched_profile_ids.include?(profile.id) }
      .map(&:conservative_prediction)

    step_predictions + extra_dynamic_predictions
  end

  def matching_profiles_for_lookup_groups(profiles, lookup_groups)
    lookup_groups.each do |profile_keys|
      matching = profiles_matching_profile_keys(profiles, profile_keys)
      return matching if matching.any?
    end

    []
  end

  def profiles_matching_profile_keys(profiles, profile_keys)
    profiles.select do |profile|
      profile_keys.any? do |step_kind, grader_name|
        profile.step_kind == step_kind && (grader_name.nil? || profile.grader_name.to_s == grader_name)
      end
    end
  end

  def missing_profile_prediction(step_kind)
    defaults = resource_profile_defaults_for(step_kind)

    defaults.merge(
      prediction_source: "defaults_only",
      fallback_reason: "missing_workflow_step_resource_profile",
      confidence_level: "defaults_only",
      attribution_confidence_level: "defaults_only",
      sample_count: 0,
      attributed_sample_count: 0,
      step_kind: step_kind
    )
  end

  def resource_profile_defaults_for(step_kind)
    Step::Kind.fetch(step_kind).resource_profile_defaults ||
      WorkflowStepResourceProfile::CONSERVATIVE_DEFAULTS
  rescue ArgumentError
    WorkflowStepResourceProfile::CONSERVATIVE_DEFAULTS
  end

  # Only workflows that are actually *executing* count as load. A workflow
  # whose next Run is merely queued contributes nothing to the host until it
  # starts -- and counting it created a feedback loop: work this budget had
  # just delayed came straight back as pressure justifying the next delay, so
  # the more admission blocked, the more it wanted to block.
  def active_workflow_pressure
    @active_workflow_pressure ||= begin
      workflows = executing_workflows
        .where.not(id: workflow.id)
        .where.not(job_id: job.id)
        .where(created_at: (now - ACTIVE_WORKFLOW_WINDOW)..)
        .includes(:job)
        .select { |candidate| admission_controlled_active_workflow?(candidate) }

      aggregate_pressure(workflows.map { |candidate| predicted_pressure_for(candidate, remaining_only: true) })
    end
  end

  def admission_controlled_active_workflow?(candidate)
    Workflow::TriggerKind.template_for(candidate.trigger_kind).queue_name.in?(%i[runs merges]) &&
      !candidate.infrastructure_workflow?
  rescue ArgumentError
    true
  end

  def aggregate_pressure(items)
    {
      "duration_seconds" => items.sum { |item| item.fetch("duration_seconds").to_f }.round,
      "cpu_pressure" => items.sum { |item| item.fetch("cpu_pressure").to_f }.round(1),
      "io_pressure" => items.sum { |item| item.fetch("io_pressure").to_f }.round(1),
      "memory_used_percent" => (items.map { |item| item.fetch("memory_used_percent").to_f }.max || 0.0).round(1),
      "high_cost_count" => items.count { |item| item.fetch("high_cost") },
      "workflow_count" => items.size,
      "profile_count" => items.sum { |item| item.fetch("profile_count").to_i },
      "prediction_sources" => items.flat_map { |item| item.fetch("prediction_sources", {}).to_a }
        .each_with_object(Hash.new(0)) { |(source, count), totals| totals[source] += count }
        .to_h
    }
  end

  def pressure_payload(candidate:, active:)
    {
      "candidate" => candidate,
      "active" => active,
      "projected" => {
        "cpu_pressure" => (candidate.fetch("cpu_pressure") + active.fetch("cpu_pressure")).round(1),
        "io_pressure" => (candidate.fetch("io_pressure") + active.fetch("io_pressure")).round(1),
        "memory_used_percent" => [ candidate.fetch("memory_used_percent"), active.fetch("memory_used_percent") ].max.round(1),
        "high_cost_count" => active.fetch("high_cost_count") + (candidate.fetch("high_cost") ? 1 : 0)
      },
      "host" => host_pressure
    }
  end

  def active_run_count
    @active_run_count ||= Run.running_agent_runs.count
  end

  def active_agentic_run_count
    @active_agentic_run_count ||= Run
      .where(state: "running")
      .joins(step: :workflow)
      .where(steps: { kind: Step::AGENTIC_KINDS })
      .where(workflows: { trigger_kind: admission_controlled_trigger_kinds })
      .count
  end

  def healthy_worker_count
    @healthy_worker_count ||= latest_worker_samples.count do |sample|
      sample.memory_used_percent.to_f < HARD_MEMORY_USED_PERCENT &&
        sample.data_root_used_percent.to_f < HARD_DATA_ROOT_USED_PERCENT
    end
  end

  def minimum_progress_floor_capacity
    healthy_worker_count
  end

  def minimum_progress_floor_available?
    return false if step.present?

    minimum_progress_floor_capacity.positive? &&
      minimum_progress_floor_slots_used < minimum_progress_floor_capacity
  end

  # A work-in-progress limit on Job work: admit no more attempts once this many
  # are already under way, so some finish before more start. Without it a burst
  # of filed Jobs all reached a prepared workspace and then sat mid-pipeline --
  # eighty-five of them at once, holding disk on the same hosts the work still
  # needed, with none of them close to done.
  #
  # Deliberately only at first admission (`step.present?` is a phase boundary
  # of a workflow that was already admitted): once an attempt is in flight,
  # nothing about this limit may stand in its way again -- not its next phase,
  # and not the graders it fans out across the fleet. The limit exists to pace
  # starts, not to add friction to work in progress.
  #
  # Only running workflows count, so a terminal one stops counting the moment
  # it finishes whatever is still on disk behind it. Like the global agent-run
  # cap this is best-effort: a burst admitted inside the same moment can
  # overshoot by a few before any of them reaches `running`.
  def in_flight_limit_reached?
    return false if step.present?
    return false if urgent?
    return false unless job_work_candidate?

    limit = AppSetting.max_in_flight_workflows
    return false unless limit.positive?

    in_flight_job_workflow_count >= limit
  end

  def job_work_candidate?
    WorkDefinitions.job_work_workflow_kinds.include?(workflow.trigger_kind)
  end

  def in_flight_job_workflow_count
    Workflow
      .where(state: "running", trigger_kind: WorkDefinitions.job_work_workflow_kinds)
      .where.not(id: workflow.id)
      .count
  end

  def landing_capacity_reserved_for_queue?
    return false if step.present?
    return false if landing_candidate?
    return false unless medium_or_lower?

    blocked_landing_work_waiting?
  end

  def landing_candidate?
    kind = workflow.work_unit&.kind
    return true if kind.present? && WorkDefinitions.landing_work_unit_kinds.include?(kind)

    WorkDefinitions.landing_workflow_kinds.include?(workflow.trigger_kind)
  end

  def blocked_landing_work_waiting?
    WorkUnit
      .joins(:workflow)
      .where(kind: WorkDefinitions.landing_work_unit_kinds)
      .where(state: "blocked", blocked_reason: %w[admission_control resource_safety])
      .where(workflows: { state: %w[queued running] })
      .where.not(workflow_id: workflow.id)
      .exists?
  end

  def minimum_progress_floor_slots_used
    active_agentic_run_count + active_minimum_progress_handoff_count
  end

  def active_minimum_progress_handoff_count
    @active_minimum_progress_handoff_count ||= begin
      candidates = active_workflow_scope
        .where.not(id: workflow.id)
        .where.not(job_id: job.id)
        .where(created_at: (now - ACTIVE_WORKFLOW_WINDOW)..)
        .where.not(id: workflow_ids_with_agentic_runs)
        .select { |candidate| admission_controlled_active_workflow?(candidate) }
      overrides = admission_overrides_by_workflow_id(candidates)
      candidates.count { |candidate| minimum_progress_handoff_slot?(overrides[candidate.id]) }
    end
  end

  # The candidates are every recent active Workflow in the system, so read
  # their admission overrides in one query rather than one per Workflow: that
  # read made each Workflow start, and so each confirmed chat proposal, cost
  # two more queries for every other Workflow already running.
  def admission_overrides_by_workflow_id(candidates)
    return {} if candidates.empty?

    WorkflowArtifactValue
      .where(workflow_id: candidates.map(&:id), key: "workflow_admission_override")
      .pluck(:workflow_id, :value)
      .to_h
  end

  def minimum_progress_handoff_slot?(override)
    override = override.to_h

    (override["reason"] || override[:reason]) == "minimum_progress_floor"
  end

  def workflow_ids_with_agentic_runs
    Step
      .where(kind: Step::AGENTIC_KINDS)
      .joins(:runs)
      .select(:workflow_id)
      .distinct
  end

  # Which gate the floor is overriding, for the decision record. The floor is
  # now a genuine anti-stall backstop rather than the main path -- when 88% of
  # admissions came through it, that was the predictive gates refusing
  # everything, not the floor doing its job.
  def minimum_progress_floor_reason(_candidate, _active, _pressure)
    return "worker_host_pressure_high" if broad_soft_host_pressure?

    nil
  end

  def admission_controlled_trigger_kinds
    @admission_controlled_trigger_kinds ||= Workflow::TriggerKind.values.select do |trigger_kind|
      Workflow::TriggerKind.template_for(trigger_kind).queue_name.in?(%i[runs merges])
    rescue ArgumentError
      true
    end
  end

  def repository_active_workflow_count
    @repository_active_workflow_count ||= active_workflows_with_runs.joins(:job)
      .where(jobs: { repository_id: repository.id })
      .where.not(id: workflow.id)
      .where.not(job_id: job.id)
      .count
  end

  def active_workflows_with_runs
    active_workflow_scope
      .left_outer_joins(steps: :runs)
      .where("workflows.state = ? OR runs.state IN (?)", "running", %w[ queued running ])
      .distinct
  end

  # The load-bearing subset of the above: a Run that has actually started.
  # `active_workflows_with_runs` stays as it is for the repository-concurrency
  # count, where "how much work is open on this repo" is the right question.
  def executing_workflows
    active_workflow_scope
      .joins(steps: :runs)
      .where(runs: { state: "running" })
      .distinct
  end

  def active_workflow_scope
    Workflow.where(id: active_work_unit_workflow_ids)
  end

  def active_work_unit_workflow_ids
    WorkUnit
      .where(state: WorkUnits::Ownership::RUNNABLE_STATES)
      .where.not(workflow_id: nil)
      .select(:workflow_id)
      .distinct
  end

  def host_pressure
    @host_pressure ||= begin
      samples = latest_worker_samples
      payload = samples.any? ? measured_host_pressure(samples) : neutral_host_pressure
      payload.merge(
        "telemetry_state" => telemetry_state,
        "observed_since" => (now - HOST_SAMPLE_WINDOW).iso8601
      )
    end
  end

  def measured_host_pressure(samples)
    {
      "sample_count" => samples.size,
      "max_cpu_pressure" => samples.map { |sample| [ sample.cpu_pressure_some, sample.cpu_pressure_full ].compact.max.to_f }.max.to_f.round(1),
      "max_io_pressure" => samples.map { |sample| [ sample.io_pressure_some, sample.io_pressure_full ].compact.max.to_f }.max.to_f.round(1),
      "max_memory_used_percent" => samples.map { |sample| sample.memory_used_percent.to_f }.max.to_f.round(1),
      "max_data_root_used_percent" => samples.map { |sample| sample.data_root_used_percent.to_f }.max.to_f.round(1),
      "headroom" => {
        "cpu_pressure" => [ CPU_BUDGET - samples.map { |sample| [ sample.cpu_pressure_some, sample.cpu_pressure_full ].compact.max.to_f }.max.to_f, 0.0 ].max.round(1),
        "io_pressure" => [ IO_BUDGET - samples.map { |sample| [ sample.io_pressure_some, sample.io_pressure_full ].compact.max.to_f }.max.to_f, 0.0 ].max.round(1),
        "memory_used_percent" => [ MEMORY_BUDGET - samples.map { |sample| sample.memory_used_percent.to_f }.max.to_f, 0.0 ].max.round(1),
        "data_root_used_percent" => [ HARD_DATA_ROOT_USED_PERCENT - samples.map { |sample| sample.data_root_used_percent.to_f }.max.to_f, 0.0 ].max.round(1)
      },
      "locality" => pressure_locality_payload(samples)
    }
  end

  # No WorkerHostHealthSample rows landed in the sampling window. This is a
  # monitoring gap (e.g. the per-worker heartbeat thread never started), not
  # evidence that hosts are idle or maxed out — so it gets an explicit,
  # documented neutral/zero-pressure profile (full headroom) rather than a
  # synthesized worst case. `telemetry_state` on the payload tells downstream
  # consumers this reading is "no data," not "measured idle."
  def neutral_host_pressure
    {
      "sample_count" => 0,
      "max_cpu_pressure" => 0.0,
      "max_io_pressure" => 0.0,
      "max_memory_used_percent" => 0.0,
      "max_data_root_used_percent" => 0.0,
      "headroom" => {
        "cpu_pressure" => CPU_BUDGET,
        "io_pressure" => IO_BUDGET,
        "memory_used_percent" => MEMORY_BUDGET,
        "data_root_used_percent" => HARD_DATA_ROOT_USED_PERCENT
      },
      "locality" => {
        "scope" => "unknown",
        "pressure_localized" => false,
        "pressured_storage_key_count" => 0,
        "healthy_storage_key_count" => 0,
        "healthy_alternatives_present" => false,
        "pressured_storage_keys" => [],
        "healthy_alternative_storage_keys" => []
      }
    }
  end

  def pressure_locality_payload(samples)
    by_storage_key = samples.group_by { |sample| sample.worker_storage_key.presence || sample.hostname }
    key_payloads = by_storage_key.map { |storage_key, key_samples| storage_key_pressure_payload(storage_key, key_samples) }
    pressured = key_payloads.select do |payload|
      WorkerHealthSampleAnalysis::LEVEL_ORDER.fetch(payload.fetch("health_level"), 0) >=
        WorkerHealthSampleAnalysis::LEVEL_ORDER.fetch("warning")
    end
    healthy = key_payloads.select { |payload| payload.fetch("health_level") == "ok" }

    {
      "scope" => pressure_scope(pressured, healthy, key_payloads),
      "pressure_localized" => pressured.any? && healthy.any?,
      "pressured_storage_key_count" => pressured.size,
      "healthy_storage_key_count" => healthy.size,
      "healthy_alternatives_present" => healthy.any?,
      "pressured_storage_keys" => pressured.sort_by { |payload| payload.fetch("storage_key") },
      "healthy_alternative_storage_keys" => healthy.sort_by { |payload| payload.fetch("storage_key") }
    }
  end

  def pressure_scope(pressured, healthy, key_payloads)
    return "none" if pressured.empty?
    return "localized" if healthy.any?
    return "fleet_wide" if pressured.size == key_payloads.size

    "mixed"
  end

  def storage_key_pressure_payload(storage_key, samples)
    health = samples.map { |sample| WorkerHealthSampleAnalysis.health_for(sample).stringify_keys }
    health_level = health
      .map { |sample_health| sample_health.fetch("level") }
      .max_by { |level| WorkerHealthSampleAnalysis::LEVEL_ORDER.fetch(level) } || "unknown"

    {
      "storage_key" => storage_key,
      "hostnames" => samples.map(&:hostname).uniq.sort,
      "health_level" => health_level,
      "health_reasons" => health.flat_map { |sample_health| sample_health.fetch("reasons", []) }.uniq,
      "max_cpu_pressure" => samples.map { |sample| [ sample.cpu_pressure_some, sample.cpu_pressure_full ].compact.max.to_f }.max.to_f.round(1),
      "max_io_pressure" => samples.map { |sample| [ sample.io_pressure_some, sample.io_pressure_full ].compact.max.to_f }.max.to_f.round(1),
      "max_memory_used_percent" => samples.map { |sample| sample.memory_used_percent.to_f }.max.to_f.round(1),
      "max_data_root_used_percent" => samples.map { |sample| sample.data_root_used_percent.to_f }.max.to_f.round(1),
      "last_observed_at" => samples.map(&:observed_at).compact.max&.iso8601
    }
  end

  # "present"  — fresh samples landed within HOST_SAMPLE_WINDOW.
  # "stale"    — no fresh samples, but WorkerHostHealthSample has rows on
  #              record at all (a recent gap, e.g. a missed heartbeat tick).
  # "absent"   — no WorkerHostHealthSample rows have ever been recorded for
  #              a worker host (e.g. the heartbeat thread never started).
  def telemetry_state
    @telemetry_state ||=
      if latest_worker_samples.any?
        "present"
      elsif worker_health_samples_ever_recorded?
        "stale"
      else
        "absent"
      end
  end

  def worker_health_samples_ever_recorded?
    WorkerHostHealthSample.worker_role.exists?
  end

  def latest_worker_samples
    @latest_worker_samples ||= begin
      cutoff = now - HOST_SAMPLE_WINDOW
      WorkerHostHealthSample.worker_role
        .where("observed_at >= ?", cutoff)
        .order(observed_at: :desc)
        .group_by(&:hostname)
        .values
        .map(&:first)
    end
  end

  def hard_host_pressure_reason
    reason = if host_pressure.fetch("max_memory_used_percent") >= HARD_MEMORY_USED_PERCENT
      "worker_memory_exhausted"
    elsif host_pressure.fetch("max_data_root_used_percent") >= HARD_DATA_ROOT_USED_PERCENT
      "worker_disk_exhausted"
    end
    return if reason.blank? || eligible_healthy_host_alternative?

    reason
  end

  def eligible_healthy_host_alternative?
    return false unless host_pressure.dig("locality", "healthy_alternatives_present")

    live_workers = RunQueueResolver.resolve_candidate(workflow:, step: step || workflow.first_step).details.fetch("live_workers", [])
    return true if live_workers.empty?

    eligible_storage_keys = live_workers.filter_map do |worker|
      next unless worker.fetch("eligible", false)

      worker["worker_storage_key"].presence || worker["hostname"].presence
    end

    host_pressure.dig("locality", "healthy_alternative_storage_keys").any? do |alternative|
      eligible_storage_keys.include?(alternative.fetch("storage_key"))
    end
  end

  def soft_host_pressure?
    host_pressure.fetch("max_cpu_pressure") >= SOFT_HOST_PRESSURE ||
      host_pressure.fetch("max_io_pressure") >= SOFT_HOST_PRESSURE ||
      host_pressure.fetch("max_memory_used_percent") >= SOFT_HOST_PRESSURE ||
      host_pressure.fetch("max_data_root_used_percent") >= SOFT_HOST_PRESSURE
  end

  def localized_soft_host_pressure?
    soft_host_pressure? && host_pressure.dig("locality", "healthy_alternatives_present")
  end

  def broad_soft_host_pressure?
    soft_host_pressure? && !localized_soft_host_pressure?
  end

  def admit_decision_basis(reason, _candidate)
    reason == "within_budget" ? "measured_host_pressure" : reason
  end

  def pressure_detected?(pressure)
    pressure.fetch("active").fetch("workflow_count").positive? || broad_soft_host_pressure?
  end

  def urgent_override(reason, pressure)
    decision(
      "admit_now",
      reason,
      pressure,
      override: true,
      details: details_payload(
        pressure.fetch("candidate"),
        pressure.fetch("active"),
        decision_basis: "urgent_priority_override"
      )
    )
  end

  def minimum_progress_floor_admit(reason, candidate, active, pressure)
    decision(
      "admit_now",
      "minimum_progress_floor",
      pressure,
      override: true,
      details: details_payload(
        candidate,
        active,
        decision_basis: "minimum_progress_floor"
      ).merge(
        "minimum_progress_floor_used" => true,
        "minimum_progress_floor_reason" => reason
      )
    )
  end

  def admission_control_disabled(candidate, active, pressure)
    decision(
      "admit_now",
      "admission_control_disabled",
      pressure,
      override: true,
      details: details_payload(
        candidate,
        active,
        decision_basis: "admission_control_disabled"
      ).merge(admission_control_disabled_details(candidate, active, pressure))
    )
  end

  def admission_control_disabled_details(candidate, active, pressure)
    setting = AppSetting.current
    {
      "admission_control_disabled" => true,
      "admission_control_disabled_at" => setting.workflow_admission_control_changed_at&.iso8601,
      "admission_control_disabled_by_user_id" => setting.workflow_admission_control_changed_by_user_id,
      "admission_control_disabled_by" => setting.workflow_admission_control_changed_by_user&.email_address,
      "bypassed_gates" => disabled_bypassed_gates(candidate, active, pressure)
    }.compact
  end

  def disabled_bypassed_gates(candidate, active, pressure)
    gates = []
    gates << "worker_host_pressure_high" if broad_soft_host_pressure?
    gates << "localized_worker_host_pressure_high" if localized_soft_host_pressure?
    gates << "landing_queue_capacity_reserved" if landing_capacity_reserved_for_queue?
    gates.uniq
  end

  def admit(reason, pressure = nil)
    candidate = predicted_candidate_pressure
    active = active_workflow_pressure
    pressure ||= pressure_payload(candidate: candidate, active: active)
    decision(
      "admit_now",
      reason,
      pressure,
      details: details_payload(candidate, active, decision_basis: admit_decision_basis(reason, candidate))
    )
  end

  def delay(reason, pressure, details: {})
    decision("delay_until", reason, pressure, delay_until: now + SOFT_DELAY, details: details)
  end

  def decision(action, reason, pressure, delay_until: nil, override: false, details: {})
    raise ArgumentError, "unknown admission action=#{action.inspect}" unless ACTIONS.include?(action)

    Syrus::Metrics.counter(:syrus_admission_decisions_total).increment(tags: { decision: action, reason: reason })

    Decision.new(
      action: action,
      reason: reason,
      pressure: pressure,
      delay_until: delay_until,
      override: override,
      details: details
    )
  end

  def details_payload(candidate, active, decision_basis: nil)
    {
      "candidate_high_cost" => candidate.fetch("high_cost"),
      "active_high_cost_count" => active.fetch("high_cost_count"),
      "repository_active_workflow_count" => repository_active_workflow_count,
      "active_run_count" => active_run_count,
      "active_agentic_run_count" => active_agentic_run_count,
      "active_minimum_progress_handoff_count" => active_minimum_progress_handoff_count,
      "healthy_worker_count" => healthy_worker_count,
      "telemetry_state" => telemetry_state,
      "minimum_progress_floor_capacity" => minimum_progress_floor_capacity,
      "minimum_progress_floor_slots_used" => minimum_progress_floor_slots_used,
      "minimum_progress_floor_available" => minimum_progress_floor_available?,
      "minimum_progress_floor_used" => false,
      "hard_pressure_gates_considered" => %w[worker_memory_exhausted worker_disk_exhausted],
      "soft_pressure_gates_considered" => soft_pressure_gates,
      "soft_pressure_gates_present" => disabled_bypassed_gates(candidate, active, pressure_payload(candidate: candidate, active: active)),
      "worker_pressure_scope" => host_pressure.dig("locality", "scope"),
      "worker_pressure_localized" => host_pressure.dig("locality", "pressure_localized"),
      "pressured_worker_storage_keys" => host_pressure.dig("locality", "pressured_storage_keys"),
      "healthy_alternative_worker_storage_keys" => host_pressure.dig("locality", "healthy_alternative_storage_keys"),
      "job_priority" => job.priority,
      "trigger_kind" => workflow.trigger_kind,
      "decision_basis" => decision_basis,
      "prediction_source" => candidate.fetch("primary_prediction_source"),
      "attribution_confidence_levels" => candidate.fetch("attribution_confidence_levels"),
      "fallback_reasons" => candidate.fetch("fallback_reasons")
    }.compact
  end

  def soft_pressure_gates
    %w[
      worker_host_pressure_high
      localized_worker_host_pressure_high
      bootstrap_missing_profiles
      landing_queue_capacity_reserved
      predicted_budget_pressure_high
      pending_high_cost_work
      repository_concurrency_budget_exhausted
    ]
  end
end
