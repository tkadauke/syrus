module ManualAgenticRun
  class Enqueuer
    Result = Data.define(:job, :workflow, :run, :base_result)

    def self.call(user:, job:, base:, instructions:, reason:, push: true, failed_workflow_id: nil, agent_provider: nil,
                  github_access: false, destructive_github_operations: false, expected_outcomes: nil,
                  state_mutations: false, publication_target: nil, reviewed_source: nil)
      new(
        user: user, job: job,
        base: base,
        instructions: instructions,
        reason: reason,
        push: push,
        failed_workflow_id: failed_workflow_id,
        agent_provider: agent_provider, github_access: github_access, state_mutations:, publication_target:, reviewed_source:,
        destructive_github_operations: destructive_github_operations, expected_outcomes: expected_outcomes
      ).call
    end

    def initialize(user:, job:, base:, instructions:, reason:, push:, failed_workflow_id:, agent_provider:,
                   github_access: false, destructive_github_operations: false, expected_outcomes: nil,
                   state_mutations: false, publication_target: nil, reviewed_source: nil)
      @user = user
      @job = job
      @base = base.to_s
      @instructions = instructions.to_s.strip
      @reason = reason.to_s.strip
      @push = push != false
      @failed_workflow_id = failed_workflow_id
      @agent_provider = agent_provider.to_s.strip.presence
      @github_access = github_access == true
      @state_mutations = state_mutations == true
      @publication_target = publication_target
      @reviewed_source = reviewed_source
      @destructive_github_operations = destructive_github_operations == true
      @expected_outcomes = expected_outcomes.to_h.deep_stringify_keys
    end

    def call
      validate!
      base_result = BaseSelection.for(@base).new(job: @job, payload: base_payload).resolve
      raise ArgumentError, base_result.message unless base_result.success?

      StateTransition.with_source("operator", user: @user) do
        intervention = reserve!(base_result)
        workflow = intervention.resulting_workflow
        run = WorkUnits::Launcher.start!(workflow).run
        raise ArgumentError, "manual agentic run workflow start was deferred." unless run

        intervention.update!(resulting_run: run, resulting_step: run.step)
        audit!(run, workflow, base_result)
        Result.new(job: @job.reload, workflow: workflow, run: run, base_result: base_result)
      end
    end

    private

    def reserve!(base_result)
      ApplicationRecord.transaction(requires_new: true) do
        Lineage.lock!(@job)
        validate!
        payload = artifacts(base_result)
        if @github_access
          payload["break_glass_lock_keys"] = BreakGlass::Fence.take_keys!(@job)
          previous = @job.workflows.where(trigger_kind: repair_kind).reorder(id: :desc).first
          payload["previous_break_glass_workflow_id"] = previous.id if previous&.problem_code == BreakGlass::Completion::CODE
        end
        workflow = WorkUnits::Launcher.instantiate(
          kind: repair_kind, job: @job, artifacts: payload, agent_provider: @agent_provider
        )
        if @github_access && payload["failed_workflow_id"]
          source = @job.workflows.failed.find(payload.fetch("failed_workflow_id"))
          WorkflowWorkspaceLifecycle.record_identity!(workflow, hostname: source.last_workspace_hostname,
            storage_key: source.last_workspace_storage_key, actor: "break_glass") unless source.cleaned_up_at
        end
        record_intervention!(workflow)
      end
    end

    def repair_kind
      @github_access ? Workflows::BreakGlassRepair.trigger_kind : Workflows::ManualAgenticRun.trigger_kind
    end

    def validate!
      if @reviewed_source && (@base != "current_pr_branch" || @job.branch_name != @reviewed_source.fetch("branch"))
        raise PendingActions::PreconditionMoot.new(I18n.t("repairs.target_changed"), reason_code: "publication_target_changed")
      end
      raise ArgumentError, "reason is required" if @reason.blank?
      raise ArgumentError, "instructions are required" if @instructions.blank?
      raise ArgumentError, "Job is closed." unless @job.open?
      raise ArgumentError, "push requires an existing PR branch." if @push && @job.branch_name.blank?
      raise ArgumentError, "push requires an existing PR." if @push && (@job.pr_number.presence || @job.external_pr_number.presence).blank?
      raise ArgumentError, "fresh_checkout cannot push to the existing PR branch; use current_pr_branch or disable push." if @push && @base == "fresh_checkout"
      if REPAIR_KINDS.any? { |kind| WorkUnits::Ownership.active_for_job_kind?(@job, kind) }
        raise ArgumentError, "A manual agentic run is already active for this Job."
      end
      raise ArgumentError, I18n.t("repairs.state_requires_access") if @state_mutations && !@github_access
      if @github_access && @push && @publication_target != ManualAgenticRun.publication_target(@job)
        raise PendingActions::PreconditionMoot.new(I18n.t("repairs.target_changed"), reason_code: "publication_target_changed")
      end
      raise ArgumentError, "expected outcomes are required for GitHub access." if @github_access && @expected_outcomes.blank?
      if @github_access
        gate = Repairs::Availability.new(@job).break_glass
        raise PendingActions::PreconditionMoot.new(gate.message, reason_code: gate.reason_code) unless gate.available?
      end
      raise ArgumentError, "destructive operations require GitHub access." if @destructive_github_operations && !@github_access
    end

    def base_payload
      { "reviewed_source" => @reviewed_source, "failed_workflow_id" => @failed_workflow_id, "github_access" => @github_access }.compact
    end

    def artifacts(base_result)
      base_result.artifacts.merge(
        "manual_agentic_run_instructions" => @instructions,
        "manual_agentic_run_reason" => @reason,
        "manual_agentic_run_push" => @push,
        "manual_agentic_run_requested_at" => Time.current.iso8601,
        "repair_action" => repair_kind,
        "repair_reason" => @reason,
        "manual_agentic_run_github_access" => @github_access,
        "break_glass_state_mutations" => @state_mutations,
        "break_glass_publication_target" => @publication_target,
        "manual_agentic_run_github_destructive" => @destructive_github_operations,
        "manual_agentic_run_expected_outcomes" => @expected_outcomes
      )
    end

    def record_intervention!(workflow)
      RecoveryIntervention.create!(
        job: @job, resulting_workflow: workflow,
        source_workflow: @job.workflows.find_by(id: workflow.artifact("failed_workflow_id")),
        actor_type: "operator", actor_id: @user.id, actor_display: @user.display_name,
        origin: "mcp_manual_agentic_run", action: @github_access ? "break_glass" : repair_kind,
        recovery_kind: repair_kind, recovery_mode: @base, reason: @reason,
        guidance: @instructions, performed_at: Time.current
      )
    end

    def audit!(run, workflow, base_result)
      JobLog.append!(
        run: run,
        chunk: "[operator repair] started #{workflow.trigger_kind} workflow ##{workflow.id}; base=#{@base}; source=#{base_result.message}; push=#{@push}; reason=#{@reason}; instructions=#{@instructions}",
        kind: "system"
      )
    end
  end
end
