module Workflows
  # Base class for v1 workflow templates. A subclass declares its chain
  # with plain step kinds and optional workflow control nodes; `instantiate(job:)`
  # creates the Workflow + the initial Step rows with `next_step_id`
  # wiring + position numbers, returns the Workflow.
  #
  # The workflow starts in `queued` state with the first step also
  # `queued`. Whoever instantiates is responsible for calling
  # StepDispatcher.advance_from (or kicking off the first Run
  # directly) once they're ready for execution to begin — the
  # template doesn't auto-start so creation can happen inside a
  # transaction without firing background jobs prematurely.
  class Base
    class << self
      attr_accessor :step_kinds
    end

    # Subclasses use this DSL to declare their chain:
    #   class Initial < Base
    #     steps :implement, :summarize, :pr_open
    #   end
    # Control nodes are allowed as top-level nodes only, except that a
    # Workflows::Try failure branch may declare its own recovery segment
    # with RetryUntil/Loop/Try nodes:
    #   steps :prepare,
    #         Workflows::Loop.new(max_iterations: 5, steps: [:implement, :grade]),
    #         :summarize
    def self.steps(*kinds)
      self.step_kinds = normalize_chain_template(kinds).freeze
    end

    def self.trigger_kind
      raise NotImplementedError, "#{name} must define `trigger_kind`"
    end

    def self.agentic? = true

    def self.queue_name = :runs
    def self.required_toolchain = nil
    def self.skip_push?(workflow) = false
    def self.host_affinity_queue(workflow) = nil
    def self.workspace_initializer(workflow, path) = nil

    # `workflow.priority` overrides `job.priority` for this workflow's
    # dispatch when it has been explicitly set away from the default
    # (e.g. a low-priority deferred workflow that should queue behind
    # the job's own work). Workflows that never touch their own
    # `priority` column stay on `job.solid_queue_priority` unchanged.
    def self.solid_queue_priority(workflow)
      job = workflow.job
      return job.solid_queue_priority if workflow.priority == Workflow::DEFAULT_PRIORITY

      Job::PRIORITY_TO_SQ.fetch(workflow.priority, job.solid_queue_priority)
    end

    # Lifecycle hooks. The Workflow model invokes the matching hook
    # on the workflow-template class via Workflow#dispatch_hook after
    # the model handles generic concerns (timestamps, workspace
    # cleanup). Hooks receive the Workflow model instance.
    #
    # Subclasses override what they care about — e.g. PrFeedback marks
    # feedback as addressed in after_success, Rebase re-dispatches
    # auto-merge after a successful rebase. Defaults are no-ops so
    # adding a new template doesn't require declaring stubs.
    #
    # Exceptions raised here are caught and logged by
    # Workflow#dispatch_hook — a hook failure must NOT roll back the
    # state transition that already happened.
    def self.after_success(workflow); end
    def self.after_fail(workflow); end
    def self.after_cancel(workflow); end

    # Build the Workflow + Steps for the given job. Returns the
    # persisted Workflow with its steps. `artifacts` seeds the
    # workflow with structured input that downstream step handlers
    # read — PrFeedback wants `pr_comments`, CiFailure wants
    # `failed_checks` + `head_sha`. Handlers compose their prompts
    # from these at run time, so the polling job (or controller)
    # doesn't need to know prompt internals.
    def self.instantiate(
      job:,
      artifacts: nil,
      agent_provider: nil,
      model: nil,
      effort_level: nil,
      planned_execution_requirements: nil
    )
      chain_template = steps_for(job)
      raise "no steps declared for #{name}" if chain_template.nil? || chain_template.empty?

      effective_artifacts = (artifacts || {}).merge(plugin_workflow_artifacts(job))
      effective_chain_template = chain_template
      gate_step_kinds = serialize_chain_template(effective_chain_template).filter_map do |node|
        node["steps"]&.last if node["type"] == "loop"
      end
      gate_snapshots = Workflows::ReviewGateRegistry.definitions.filter_map do |gate|
        gate.snapshot if gate_step_kinds.include?(gate.step_kind)
      end
      effective_artifacts["review_gate_contributions"] = gate_snapshots if gate_snapshots.any?
      if (skip_reason = job.prepare_skip_reason)
        effective_chain_template = effective_chain_template.reject { |node| node == "prepare" }
        effective_artifacts = (effective_artifacts || {}).merge(
          "prepare_skipped" => true,
          "prepare_skipped_reason" => skip_reason
        )
      end

      # workflow-engine-v3 primitive D: record where this graph came from. A
      # repo-local template that shadows a built-in and leaves no trace is a
      # debugging trap; Syrus already learned that with skills, which is why
      # this resolution copies Skills.for.
      resolution = WorkflowTemplates.for(
        key: trigger_kind.to_s,
        built_in_graph: serialize_chain_template(effective_chain_template)
      )
      effective_artifacts = (effective_artifacts || {}).merge(resolution.provenance)

      provider_selection = agent_provider.present? ? "explicit" : "default"
      explicit_candidate = ProviderRouting::AvailabilitySelector.candidate(
        provider: agent_provider.presence || job.workflow_agent_provider || job.agent_provider || job.user.agent_provider,
        model: model.presence,
        effort_level: effort_level.presence
      )
      routed_selection = if agent_provider.present?
        ProviderRouting::AvailabilitySelector::Decision.new(
          candidate: explicit_candidate,
          original_candidate: explicit_candidate,
          reason: nil,
          availability: nil,
          candidate_availability: nil,
          decided_at: Time.current,
          exhausted: false,
          routing_resolution: nil
        )
      else
        ProviderRouting::AvailabilitySelector.call(
          job: job,
          task_key: trigger_kind,
          workflow_trigger_kind: trigger_kind,
          original_candidate: explicit_candidate
        )
      end
      # A hold deliberately has no selected candidate. Keep the workflow's
      # provider columns valid using the pre-routing value while the routing
      # decision artifact remains the source of truth and dispatch refuses to
      # create a Run.
      resolved_candidate = routed_selection.candidate || explicit_candidate
      model_selection = model.present? ? "explicit" : "default"
      effort_level_selection = effort_level.present? ? "explicit" : "default"
      effective_artifacts = (effective_artifacts || {}).merge(
        "agent_provider_selection" => provider_selection,
        "agent_provider_routing_decision" => routed_selection.artifact,
        "model_selection" => model_selection,
        "effort_level_selection" => effort_level_selection
      )

      workflow = Workflow.transaction do
        wf = Workflow.create!(
          job: job,
          trigger_kind: trigger_kind,
          agent_provider: resolved_candidate.provider,
          model: model.presence || resolved_candidate.model,
          effort_level: effort_level.presence || resolved_candidate.effort_level,
          chain_template: resolution.graph,
          artifacts: effective_artifacts,
          **planned_execution_workflow_attributes(job, planned_execution_requirements)
        )
        steps = materialize_steps!(wf, effective_chain_template)
        link_steps!(steps)
        wf
      end
      ProviderRouting::HoldAdmission.apply!(workflow: workflow, decision: routed_selection)
      workflow
    end

    # Each Step points to its successor through next_step_id (the last one's
    # stays nil) and, as workflow-engine-v3 A5's graph edge, depends on its
    # predecessor, so "find next" can be a ready-set query rather than a
    # walk. Fan-in steps get their real predecessors later, when GraderFanout
    # materializes them. Both edges of a Step are written in one update.
    def self.link_steps!(steps)
      steps.each_with_index do |step, index|
        edges = {}
        edges[:next_step_id] = steps[index + 1].id if index + 1 < steps.size
        edges[:depends_on_ids] = [ steps[index - 1].id ] if index.positive?
        step.update!(edges) if edges.any?
      end
    end

    def self.steps_for(_job)
      step_kinds
    end

    def self.planned_execution_workflow_attributes(job, requirements = nil)
      requirement = requirements || PlannedExecutionRequirement.from_record(job)
      {
        planned_execution_project_label: requirement.project_label,
        planned_execution_target_label: requirement.target_label,
        planned_execution_capabilities: requirement.capabilities,
        planned_execution_source: requirement.source
      }
    end

    def self.plugin_workflow_artifacts(job)
      Syrus::PluginRegistry.providers_for(:workflow_artifact_contributor).each_with_object({}) do |provider, artifacts|
        contributor = provider.is_a?(String) ? provider.constantize : provider
        result = Syrus::PluginInvocation.call(
          extension_point: :workflow_artifact_contributor, provider: contributor, operation: :for_job, on_decline: {}
        ) { contributor.for_job(job) }
        artifacts.merge!(Syrus::PluginInvocation.value(result).to_h)
      end
    end

    def self.prepare_skipped_for?(job)
      job.skip_prepare?
    end

    # Fetches and parses the repository's default-branch `.syrus.yml`
    # exactly once. Callers that consult more than one Repo*Plan while
    # building a chain (Initial, Retry, CodingHandoff, MainBranchRepair,
    # LocalModeHandoff) should call this at the top of `steps_for` and pass
    # the result to `adversarial_review_loop`/`visual_review_loop`/
    # `grader_retry_loop`/`initial_pr_finish_steps`/`adversarial_review_rounds`
    # via `syrus_yml:` -- otherwise each of those independently re-fetches
    # the same file at the same ref. Call sites that only ever touch one
    # Repo*Plan can omit `syrus_yml:` and let the helper resolve it itself.
    def self.resolve_default_branch_syrus_yml(job)
      RepoDefaultBranchSyrusYml.for_job(job)
    end

    # When the caller already resolved `syrus_yml:` (Initial, Retry,
    # CodingHandoff, MainBranchRepair, LocalModeHandoff), reuse it via the
    # thin `plan_class.from_syrus_yml` adapter. When it wasn't resolved
    # (every other call site), fall back to `plan_class.for_job(job)` so
    # those callers keep making their own independent fetch, unchanged --
    # this also keeps them stubbable via `Repo*Plan.for_job` in specs that
    # don't pass `syrus_yml:`.
    def self.resolve_plan(plan_class, job, syrus_yml)
      syrus_yml ? plan_class.from_syrus_yml(syrus_yml) : plan_class.for_job(job)
    end

    def self.prepare_then(job, *nodes)
      chain = [ "prepare", *nodes.flatten ].compact
      without_skipped_prepare(job, chain)
    end

    def self.without_skipped_prepare(job, chain)
      prepare_skipped_for?(job) ? chain.reject { |node| node == "prepare" } : chain
    end

    # Every review loop's iteration 1 reviews work an `agent_step` already
    # produced outside the loop (see Workflows::Loop), rather than pairing
    # a fresh agent_step with the review on every iteration. Every workflow
    # that builds this loop now has a real agent step (`implement`/`respond`)
    # that always runs before the loop is consulted -- either a bare leading
    # step, or the previous loop's own last repair -- so there is no longer
    # a call site where iteration 1 needs to produce the initial draft
    # itself.
    def self.review_gate_loops(job, agent_step:, syrus_yml: nil, slot: :after_agent)
      context = { job: job, agent_step: agent_step.to_s, trigger_kind: trigger_kind.to_s, syrus_yml: syrus_yml }
      Workflows::ReviewGateRegistry.for(**context, slot: slot).map do |gate|
        Workflows::Loop.new(
          max_iterations: gate.budget(context),
          steps: [ gate.repair_step_for(context), gate.step_kind ]
        )
      end
    end

    def self.judge_loops(job, agent_step:)
      Workflows::CompositionAnchors.judges(job:, trigger_kind:, agent_step:)
    end

    def self.post_implementation_steps(job)
      Workflows::CompositionAnchors.post_implementation(job:)
    end

    def self.post_pr_steps(job)
      Workflows::CompositionAnchors.post_pr(job:)
    end

    # `autofix:` inserts the config-driven format (rubocop -a, eslint --fix,
    # gofmt -w, ... or `.syrus.yml` `formatters:`) and generate (`.syrus.yml`
    # `generated:`) steps between the agent step and the grader check on
    # every iteration, so a style-only failure or stale generated output the
    # fixer could resolve for free never costs the agent a turn. Opt-in per
    # call site rather than unconditional so ci_failure/skill/
    # main_branch_repair/external_pr_feedback (repair loops with different
    # repair semantics) aren't affected by a change scoped to
    # initial/retry/pr_comment/chat_feedback.
    #
    # For those autofix call sites, format/generate/grader Steps are only
    # materialized when the repository's `.syrus.yml` actually configures
    # them (RepoGradeLoopPlan, read pre-clone the same way as the other
    # repository plans) — none of the
    # three is configured by default, so a freshly onboarded repo with no
    # `.syrus.yml` yet gets a bare agent step with no grade loop at all. As
    # soon as any one of them is configured, the whole grade loop (the agent
    # step, whichever of format/generate are configured, and
    # grader_fanout/grader_collect together) is materialized.
    #
    # `repair_first:` (default true) mirrors Workflows::RetryUntil#repair_first:
    # the agent_step runs on every iteration including the first. Initial,
    # Retry, PrFeedback, and ChatFeedback all pass `repair_first: false` —
    # each of those workflows now has a bare `implement`/`respond` step (or
    # the review loops' own last repair) that already ran before this loop,
    # so the first grading pass should run the non-agent pipeline
    # (format/generate/graders) directly against that work; agent_step is
    # only added back in as a repair once a grader fails. `CiFailure`,
    # `Skill`, and `MainBranchRepair` call `grader_retry_loop` without
    # `autofix:` and without `repair_first:`, which routes through
    # `unconditional_grader_retry_loop` below and keeps its own default
    # `repair_first: true` — those chains have no prior agent step to grade
    # first. `ExternalPrFeedback` also has no `autofix:` (it has no
    # `.syrus.yml`-driven format/generate config to apply), but it does
    # have a review loop before this one and a bare leading `respond` for
    # the same reason initial/retry/pr_comment/chat_feedback do, so it
    # explicitly passes `repair_first: false` through to
    # `unconditional_grader_retry_loop` too.
    def self.grader_retry_loop(job, agent_step, max_iterations: AppSetting.grade_max_iterations, autofix: false, repair_first: true, syrus_yml: nil)
      return unconditional_grader_retry_loop(agent_step, max_iterations: max_iterations, repair_first: repair_first) unless autofix

      plan = resolve_plan(RepoGradeLoopPlan, job, syrus_yml)
      return (repair_first ? agent_step : nil) unless plan.any_configured?

      autofix_steps = []
      autofix_steps << :format if plan.format_configured
      autofix_steps << :generate if plan.generate_configured

      repair, check =
        if repair_first
          [ [ agent_step ] + autofix_steps, [ :grader_fanout, :grader_collect ] ]
        else
          [ [ agent_step ], autofix_steps + [ :grader_fanout, :grader_collect ] ]
        end

      Workflows::RetryUntil.new(max_iterations: max_iterations, repair_first: repair_first, repair: repair, check: check)
    end

    def self.unconditional_grader_retry_loop(agent_step, max_iterations:, repair_first: true)
      Workflows::RetryUntil.new(
        max_iterations: max_iterations,
        repair_first: repair_first,
        repair: [ agent_step ],
        check: [ :grader_fanout, :grader_collect ]
      )
    end

    # `generate:` puts the repository's `generated:` commands in front of every
    # grading pass. A landing combines branches -- a merge train's members, or
    # a PR rebased onto a base that moved -- and generated files that were
    # current on each branch go stale together, so without it a whole grading
    # round fails only to rerun a generator.
    def self.landing_grader_retry_loop(max_iterations: AppSetting.grade_max_iterations, generate: false)
      check = [ :grader_fanout, :grader_collect ]
      check = [ :generate, *check ] if generate

      Workflows::RetryUntil.new(
        max_iterations: max_iterations,
        repair_first: false,
        repair: [ :landing_fix ],
        check: check
      )
    end

    def self.landing_grader_retry_loop_with_agent_rung(generate: false)
      landing_grader_retry_loop(generate: generate).on_failure(
        StepDispatcher::LOOP_EXHAUSTED_AFTER_GRADER_FAILURE,
        [
          :merge_train_agent,
          "prepare",
          landing_grader_retry_loop(generate: generate),
          Workflows::MergeTrain.merge_train_land_with_rebase_recovery(generate: generate)
        ]
      )
    end

    # Whether the repository's default-branch `.syrus.yml` configures
    # `generated:` commands for a landing to run.
    def self.landing_generate?(job)
      RepoGradeLoopPlan.for_job(job).generate_configured
    end

    def self.grader_gate_steps
      [ "grader_fanout", "grader_collect" ]
    end

    def self.initial_pr_finish_steps(job, syrus_yml: nil)
      steps = [ "summarize", "test_plan", stack_aware_pr_open ]
      steps << "post_implementation_review" if post_implementation_review_requested?(job, trigger_kind: trigger_kind)
      steps
    end

    def self.feedback_finish_steps(job = nil)
      [
        "dependency_audit",
        "dependency_audit_pr_comment",
        "summarize_amend",
        "refresh_job_metadata",
        follow_up_push(max_iterations: AppSetting.grade_max_iterations),
        job && post_implementation_review_requested?(job, trigger_kind: trigger_kind) ? "post_implementation_review" : nil
      ].compact
    end

    def self.post_implementation_review_requested?(job, trigger_kind:)
      Syrus::Plugin::ReviewContributions.contributions(:post_implementation_review_providers).any? do |provider|
        result = Syrus::PluginInvocation.call(
          extension_point: :post_implementation_review_provider, provider:, operation: :review_needed?, on_decline: false
        ) { provider.review_needed?(job: job, trigger_kind: trigger_kind.to_s) }
        Syrus::PluginInvocation.value(result)
      end
    end

    def self.adversarial_review_rounds(job, syrus_yml: nil)
      plan = resolve_plan(RepoAdversarialReviewPlan, job, syrus_yml)
      return plan.rounds if plan.enabled?
      return plan.rounds if plan.source == ".syrus.yml" && plan.note.nil?

      AppSetting.adversarial_review_rounds
    end

    def self.security_review_rounds(job, syrus_yml: nil)
      plan = resolve_plan(RepoSecurityReviewPlan, job, syrus_yml)
      return plan.rounds if plan.enabled?
      return plan.rounds if plan.source == ".syrus.yml" && plan.note.nil?

      AppSetting.security_review_rounds
    end

    def self.follow_up_push(max_iterations: nil)
      Workflows::Try.new(:push).on_failure(
        "remote_branch_advanced_rebase_conflict",
        [
          :push_agent_rebase,
          landing_grader_retry_loop(max_iterations: max_iterations),
          :push_after_rebase
        ]
      )
    end

    # A stacked Job's finished work can conflict with its restacked parent.
    # pr_open then fails with stack_base_rebase_conflict, and this branch
    # resolves the conflict with an agent in the same workspace, re-validates
    # the result, and opens the PR. The trailing pr_open is a plain step, so a
    # second conflict fails the Workflow rather than looping.
    #
    # A replay that applies cleanly but fails post-rebase validation takes the
    # same branch: stack_base_agent_rebase replays the work again (no agent is
    # needed when it applies), and the grade loop's landing_fix repairs the
    # combined tree before the trailing pr_open publishes it.
    def self.stack_aware_pr_open(max_iterations: AppSetting.grade_max_iterations)
      Workflows::Try.new(:pr_open)
        .on_failure(Steps::PrOpen::StackBaseRebaseConflict::FAILURE_CODE, stack_base_recovery_branch(max_iterations: max_iterations))
        .on_failure(Steps::PrOpen::StackBaseValidationFailed::FAILURE_CODE, stack_base_recovery_branch(max_iterations: max_iterations))
    end

    def self.stack_base_recovery_branch(max_iterations: AppSetting.grade_max_iterations)
      [
        :stack_base_agent_rebase,
        landing_grader_retry_loop(max_iterations: max_iterations),
        :pr_open
      ]
    end

    # The serialized branch a pr_open Try node needs for `failure_code`, for a
    # Workflow whose template was persisted before that branch existed.
    def self.stack_base_recovery_branch_template(failure_code)
      node = stack_aware_pr_open.to_chain_template
      node.dig("on_failure", failure_code.to_s)
    end

    def self.normalize_chain_template(nodes)
      nodes.map do |node|
        case node
        when Workflows::Loop, Workflows::RetryUntil, Workflows::Try
          validate_control_node!(node)
          node
        when Workflows::ForEachMember, Workflows::Barrier
          # Unit-scoped nodes carry no nested chain, so there is nothing to
          # validate beyond what the node validated for itself.
          node
        when Symbol, String
          node.to_s
        else
          raise ArgumentError,
                "workflow steps must be symbols, strings, or workflow control nodes; got #{node.inspect}"
        end
      end
    end

    def self.validate_control_node!(node)
      if node.is_a?(Workflows::Try) || (node.is_a?(Workflows::RetryUntil) && node.failure_branches.present?)
        node.failure_branches.each_value do |branch|
          branch.each { |branch_node| validate_control_node!(branch_node) if branch_node.respond_to?(:to_chain_template) }
        end
      else
        nested = control_node_steps(node).any? do |step|
          step.is_a?(Workflows::Loop) || step.is_a?(Workflows::RetryUntil) || step.is_a?(Workflows::Try)
        end
        raise ArgumentError, "nested workflow control nodes are not supported" if nested
      end
    end

    def self.control_node_steps(node)
      case node
      when Workflows::Loop
        node.steps
      when Workflows::RetryUntil
        node.repair_steps + node.check_steps + node.failure_branches.values.flatten
      when Workflows::Try
        [ node.step_kind ] + node.failure_branches.values.flatten
      else
        []
      end
    end

    def self.serialize_chain_template(nodes)
      nodes.map do |node|
        if node.respond_to?(:to_chain_template)
          node.to_chain_template
        else
          { "type" => "step", "kind" => node.to_s }
        end
      end
    end

    def self.materialize_steps!(workflow, nodes)
      position = 0
      nodes.flat_map do |node|
        if node.is_a?(Workflows::Try)
          step = materialize_try_step!(workflow, node, position)
          position += 1
          step
        elsif node.is_a?(Workflows::ForEachMember) || node.is_a?(Workflows::Barrier)
          # Members are only known at run time, so the fan-out materializes as
          # one Step and inserts the per-member Steps when it runs -- the same
          # shape Steps::GraderFanout already uses. A barrier is just the Step
          # that depends on all of them (see Step#depends_on_ids).
          step = Step.create!(
            workflow: workflow,
            kind: node.step_kind,
            position: position,
            iteration: 1,
            placement_policy: placement_policy_for(workflow, node.step_kind),
            details: node.to_chain_template.slice("type", "id", "preemption")
          )
          position += 1
          step
        elsif node.is_a?(Workflows::Loop) || node.is_a?(Workflows::RetryUntil)
          loop_id = SecureRandom.uuid
          node.step_kinds.map do |kind|
            step = Step.create!(
              workflow: workflow,
              kind: kind,
              position: position,
              iteration: 1,
              loop_id: loop_id,
              placement_policy: placement_policy_for(workflow, kind)
            )
            position += 1
            step
          end
        else
          step = Step.create!(
            workflow: workflow,
            kind: node.to_s,
            position: position,
            iteration: 1,
            placement_policy: placement_policy_for(workflow, node)
          )
          position += 1
          step
        end
      end
    end

    def self.materialize_try_step!(workflow, node, position)
      Step.create!(
        workflow: workflow,
        kind: node.step_kind,
        position: position,
        iteration: 1,
        placement_policy: placement_policy_for(workflow, node.step_kind),
        details: { "try_id" => node.id }
      )
    end

    def self.placement_policy_for(workflow, kind)
      Step::Kind.fetch(kind).placement_policy_for(workflow.job.repository)
    end
  end
end
