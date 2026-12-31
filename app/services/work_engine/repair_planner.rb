module WorkEngine
  class RepairPlanner
    Plan = Data.define(
      :issue_kind,
      :action,
      :auto_executable,
      :target_type,
      :target_id,
      :affected_ids,
      :execution_steps,
      :preconditions,
      :retry_after,
      :check_after,
      :reason
    ) do
      def initialize(issue_kind:, action:, auto_executable:, target_type:, target_id:,
                     affected_ids:, execution_steps:, preconditions:, reason:,
                     retry_after: nil, check_after: nil)
        super(
          issue_kind: issue_kind.to_s,
          action: action.to_s,
          auto_executable: !!auto_executable,
          target_type: target_type.to_s,
          target_id: target_id,
          affected_ids: affected_ids.deep_stringify_keys,
          execution_steps: Array(execution_steps).map(&:to_s),
          preconditions: JSON.parse(JSON.generate(preconditions.deep_stringify_keys)),
          retry_after: retry_after,
          check_after: check_after,
          reason: reason.to_s
        )
      end

      def as_json(*)
        {
          issue_kind: issue_kind,
          action: action,
          auto_executable: auto_executable,
          target_type: target_type,
          target_id: target_id,
          affected_ids: affected_ids,
          execution_steps: execution_steps,
          preconditions: preconditions,
          retry_after: retry_after&.iso8601,
          check_after: check_after&.iso8601,
          reason: reason
        }
      end
    end

    def self.call(...) = new(...).call

    def initialize(result:, now: Time.current)
      @result = result
      @now = now
    end

    def call
      BreakGlass::Fence.unfenced(result.issues).map { |issue| policy_for(issue).plan }
    end

    private

    attr_reader :result, :now

    def policy_for(issue)
      Policies::Base.for(issue.kind).new(issue: issue, result: result, now: now)
    end

    module Policies
      class Base
        def self.for(kind)
          registry.fetch(kind.to_s, Default)
        end

        def self.registry
          @registry ||= descendants.index_by(&:issue_kind)
        end

        def self.issue_kind
          name.demodulize.underscore
        end

        def initialize(issue:, result:, now:)
          @issue = issue
          @result = result
          @now = now
        end

        def plan
          operator_plan("operator_review_recovery", "No automatic repair policy exists for #{issue.kind}.")
        end

        private

        attr_reader :issue, :result, :now

        def automatic_plan(action, target, reason, execution_steps:, preconditions: {},
                           retry_after: issue.retry_after, check_after: issue.check_after)
          build_plan(
            action,
            target,
            reason,
            auto_executable: true,
            execution_steps: execution_steps,
            preconditions: preconditions,
            retry_after: retry_after,
            check_after: check_after
          )
        end

        def waiting_plan(action, reason, target: primary_record, preconditions: {},
                         retry_after: issue.retry_after, check_after: issue.check_after)
          build_plan(
            action,
            target,
            reason,
            auto_executable: false,
            execution_steps: [],
            preconditions: preconditions,
            retry_after: retry_after,
            check_after: check_after
          )
        end

        def operator_plan(action, reason, target: primary_record, preconditions: {},
                          retry_after: issue.retry_after, check_after: issue.check_after)
          build_plan(
            action,
            target,
            reason,
            auto_executable: false,
            execution_steps: [],
            preconditions: preconditions,
            retry_after: retry_after,
            check_after: check_after
          )
        end

        def build_plan(action, target, reason, auto_executable:, execution_steps:, preconditions:, retry_after:, check_after:)
          Plan.new(
            issue_kind: issue.kind,
            action: action,
            auto_executable: auto_executable,
            target_type: target&.class&.name || "none",
            target_id: target&.id,
            affected_ids: issue.affected_ids,
            execution_steps: execution_steps,
            preconditions: preconditions,
            retry_after: retry_after,
            check_after: check_after,
            reason: reason
          )
        end

        def primary_record
          primary_work_unit || primary_run || primary_workflow || primary_step || primary_job
        end

        def primary_work_unit
          @primary_work_unit ||= WorkUnit.includes(:work_unit_locks, :work_unit_members, :workflow).find_by(id: first_id(:work_unit_ids))
        end

        def primary_work_intent
          @primary_work_intent ||= WorkIntent.find_by(id: first_id(:work_intent_ids)) || primary_work_unit&.work_intent
        end

        def primary_run
          @primary_run ||= Run.includes(:step, :job, :provider_session_metadata, :run_failure_classification).find_by(id: first_id(:run_ids))
        end

        def primary_step
          @primary_step ||= Step.find_by(id: first_id(:step_ids)) || primary_run&.step
        end

        def primary_workflow
          @primary_workflow ||=
            Workflow.includes(:job, :steps).find_by(id: first_id(:workflow_ids)) ||
            primary_run&.workflow ||
            primary_step&.workflow
        end

        def primary_job
          @primary_job ||= Job.find_by(id: first_id(:job_ids)) || primary_workflow&.job || primary_run&.job
        end

        def first_id(key)
          issue.affected_ids.fetch(key, []).first
        end

        def classification
          primary_run&.run_failure_classification
        end

        def step_kind
          return nil unless primary_step

          Step::Kind.fetch(primary_step.kind)
        rescue ArgumentError
          nil
        end

        def workspace_available?
          workflow = primary_workflow
          return false unless workflow

          evidence = result.snapshot.workspaces[workflow.id] || result.snapshot.workspaces[workflow.id.to_s]
          return evidence[:exists] if evidence&.key?(:exists)
          return evidence["exists"] if evidence&.key?("exists")

          File.directory?(WorkflowWorkspace.path_for(workflow))
        end

        # Whether this same reconcile pass concluded the workflow's workspace is
        # gone. Deliberately not `workspace_available?`, which only answers
        # "can this process see the directory" -- false for every workspace
        # that lives on another worker, which is the normal case. The
        # `workspace_missing` classification is the careful version: it already
        # excludes a live remote owner, a closed Job and a workflow with
        # nothing left to run.
        def workspace_missing_for_primary_workflow?
          workflow = primary_workflow
          return false unless workflow

          result.issues.any? do |other|
            other.kind.to_s == "workspace_missing" &&
              Array(other.affected_ids[:workflow_ids] || other.affected_ids["workflow_ids"]).include?(workflow.id)
          end
        end

        # Competing diagnoses of one failed Run (missing session, retryable
        # failure, semantic failure) must all choose the same rung.
        def ladder_plan
          if primary_workflow && ManualAgenticRun.requires_fresh_confirmation?(primary_workflow)
            return operator_plan("operator_review_retryable_failure", I18n.t("repairs.availability.fresh_confirmation_required"),
              preconditions: { operation: "hold", reason_code: "fresh_confirmation_required" })
          end

          run = primary_run
          code = RelaunchCircuit.problem(run)
          ladder = RepairLadder::SCENARIOS[code]
          if primary_step&.kind == "grader" && code.in?(%w[timeout worker_died worker_died_under_resource_pressure worker_environment_missing])
            # Distributed shards can be rerun independently. Local graders
            # retain their declared in-workspace retry and backoff policy.
            return yield unless Repairs::Availability.new(primary_job, workflow: primary_workflow).grader_rerun
            ladder = RepairLadder.scenario(code == "timeout" ? "grader_timeout_repeated" : "grader_infra")
          end
          return yield unless ladder && primary_workflow&.failed?

          if primary_workflow.auto_retry_attempts.pending.exists? || AutoRetryAttempt.unskipped.where(run:).exists?
            return waiting_plan("wait_for_repair", "A retry already owns this failure.",
              preconditions: { classification: code, operation: "wait" })
          end

          recovery = Recovery::Plan.for(primary_workflow, step: primary_step, run:)
          circuit = RelaunchCircuit.new(primary_workflow, code)
          used = circuit.used
          exhausted = used >= ladder.automatic_limit || !retry_budget_available?
          start = exhausted || recovery.operator_review_step? ? ladder.automatic_limit : used
          rung, index, candidate = ladder.select_rung(start) do |option|
            plan = send(:"plan_#{option.operation}", recovery, code) { yield }
            plan unless plan&.preconditions&.fetch("runaway_hold", false)
          end
          facts = { classification: code, rung_index: index, operation: rung.operation, used: }
          return candidate.with(preconditions: candidate.preconditions.merge(facts.deep_stringify_keys)) if candidate

          facts[:operator_rung] = rung.operation
          if exhausted
            facts[:retry_budget_available] = false
            facts[:identical_failures] = Runs::RepeatedFailure.identical_failures(run)
          end
          operator_plan(exhausted ? "operator_review_retry_budget_exhausted" : "operator_review_retryable_failure",
            "The next repair requires an operator decision (#{rung.operation}).", preconditions: facts)
        end

        def plan_resume_session(recovery, _code)
          return unless recovery.automatic? && primary_run.provider_session_metadata.present? &&
            primary_step.agentic? && primary_workflow.retry_available? &&
            !AutoRetryAttempt.branch_rewritten_since?(primary_job, primary_run)

          automatic_plan("resume_failed_step", primary_run, "Resume the captured agent session.",
            execution_steps: [ "AutoRetryJob.perform_later" ], retry_after: retry_after_for_retryable_failure)
        end

        def plan_retry_step(recovery, code)
          return unless recovery.automatic?
          candidate = yield
          return unless candidate.auto_executable
          if candidate.action == "retry_workflow" && RepairLadder.scenario(code).operations.include?(:retry_from_source)
            # Prefer a verified checkout to replaying an entire implementation.
            return if plan_retry_from_source(recovery, code)
          end
          return candidate unless candidate.action == "resume_failed_step"
          return candidate if recovery.problem_code == "worker_died"

          automatic_plan("retry_failed_step", primary_run, "Retry the failed step with a fresh session.",
            execution_steps: [ "AutoRetryJob.perform_later" ], retry_after: retry_after_for_retryable_failure)
        end

        def plan_retry_from_source(_recovery, _code)
          plan_mode(:retry_from_source) do
            automatic_plan("retry_from_source", primary_run, "Run retry_from_source against the verified source.",
              execution_steps: [ "AutoRetryJob.perform_later" ], retry_after: retry_after_for_retryable_failure)
          end
        end

        def plan_rerun_graders(_recovery, _code)
          plan_mode(:rerun_graders) do
            automatic_plan("rerun_graders", primary_run, "Run rerun_graders against the verified source.",
              execution_steps: [ "AutoRetryJob.perform_later" ], retry_after: retry_after_for_retryable_failure)
          end
        end

        def plan_mode(operation)
          entry = Repairs::Availability.new(primary_job, workflow: primary_workflow).public_send(operation)
          if entry.reason_code.to_s.in?(%w[active_work_lock active_run no_capable_worker])
            return waiting_plan("wait_for_repair", entry.message)
          end
          return unless entry.available?

          yield
        end

        def plan_rebuild_train(_recovery, _code)
          return unless rebuild_unit_retry?

          rebuild_work_unit.with(execution_steps: [ "AutoRetryJob.perform_later" ])
        end

        def plan_rebase(_recovery, _code)
          # Only queue-owned mechanical rebases are automatic.
          waiting_plan("wait_for_rebase", "The rebase poller owns the mechanical rebase.") if
            primary_workflow.trigger_kind.in?(RebaseWorkflowSelector::TRIGGER_KINDS)
        end

        def plan_hold(_recovery, _code)
          branch = primary_workflow.problem&.missing_base_branch
          return unless branch.present? && branch == primary_job.repository.base_default_branch
          return if RepositoryConfigIssue.open_issues.exists?(repository: primary_job.repository, kind: "base_branch_missing")

          automatic_plan("hold_repository_schedule", primary_run, "Hold the schedule until the base branch returns.",
            execution_steps: [ "RepositoryConfigIssue.open_from_problem!" ])
        end

        def plan_deploy_fix(_recovery, _code)
          unless RelaunchCircuit.deploy_changed?(primary_run)
            return waiting_plan("wait_for_repair", "Wait for a different Syrus revision before retrying this defect.")
          end
          return if primary_job.runaway_protection.present? || primary_workflow.provider_routing_holds.active.exists?
          return if AutoRetryAttempt.branch_rewritten_since?(primary_job, primary_run)
          return unless primary_workflow.retry_available? && primary_step.latest_run == primary_run
          return unless RetryFailedStepEnqueuer.failed_step_for(primary_workflow) == primary_step

          plan_mode(:retry_step) do
            automatic_plan("retry_failed_step", primary_run, "Retry once after a Syrus deployment.",
              execution_steps: [ "AutoRetryJob.perform_later" ], retry_after: nil)
          end
        end

        def plan_switch_provider(recovery, code)
          return if primary_workflow.provider_routing_holds.active.exists?
          if Repairs::AgentRetry::AUTOMATIC_SWITCH.include?(code) && primary_step.agentic? && primary_workflow.retry_available?
            choice = Repairs::AgentRetry.new(primary_step).automatic_switch(primary_run)
            if choice
              return automatic_plan("switch_provider", primary_run, "Retry the failed step on an available alternate provider.",
                execution_steps: [ "AutoRetryJob.perform_later" ], preconditions: { provider: choice.provider, in_place: true })
            end
            return yield if provider_reset_aware_classification? && recovery.automatic?
            return
          end
          # The delayed quota retry already follows a changed default in place.
          if provider_reset_aware_classification? && recovery.automatic? && primary_job.job_provider_setting_default? &&
              primary_job.workflow_agent_provider.present? && primary_job.workflow_agent_provider != primary_run.agent_provider
            return yield
          end
          if retry_whole_workflow_safe? && primary_job.runaway_protection.blank?
            provider = RelaunchCircuit.alternate_provider(primary_run)
          end
          unless provider
            return unless provider_reset_aware_classification? && recovery.automatic?

            delayed = yield
            return delayed if delayed.auto_executable
            return
          end

          automatic_plan("switch_provider", primary_run, "Retry on an available alternate provider.",
            execution_steps: [ "AutoRetryJob.perform_later" ], preconditions: { provider: })
        end

        def retry_budget_available?
          run = primary_run
          return false unless run

          attempt_number = attempt_number_for_retryable_failure(run)
          attempt_number.present? && attempt_number <= retry_budget_limit(retry_classification_for(run)) &&
            !Runs::RepeatedFailure.budget_exhausted?(run) &&
            Runs::RepeatedFailure.outage_retry_window_open?(run, now: now)
        end

        def retry_budget_exhausted_plan
          operator_plan(
            "operator_review_retry_budget_exhausted",
            "The retry classification has exhausted its automatic retry budget.",
            preconditions: {
              retry_budget_available: false,
              classification: classification&.classification || primary_run&.agent_outcome,
              identical_failures: (Runs::RepeatedFailure.identical_failures(primary_run) if primary_run&.step)
            }.compact
          )
        end

        def retry_budget_limit(retry_classification)
          RepairLadder.automatic_limit_for(retry_classification)
        end

        def retry_whole_workflow_safe?
          workflow = primary_workflow
          job = primary_job
          return false unless workflow && job
          definition = work_definition_for(workflow)
          return false if definition&.child? && definition.manages_own_job_lifecycle?

          workflow.retry_as_new_workflow_available? &&
            job.open? &&
            !active_runtime_work_for_job?(job) &&
            !workflow.landing_workflow?
        end

        # Routed through the shared resolver (workflow-engine-v3 primitive B)
        # instead of asking the work definition's retry policy directly: the
        # policy is still what answers -- it is tier 3 of that rule -- but
        # going through Remediation::Resolver is what lets a future step or
        # template override take precedence here too, the same way
        # RetryFailedStepEnqueuer#remediation_for already works.
        def rebuild_unit_retry?
          return false unless primary_workflow && primary_step

          Remediation::Resolver.call(step: primary_step, workflow: primary_workflow).rebuild_unit?
        end

        def rebuild_work_unit
          # The dispatcher refuses a rebuild a runaway-protected member's spent
          # consent holds (MergeTrains::RunawayHold); planning it anyway would
          # be skipped on every pass. Hand it to the operator instead.
          if (held = runaway_hold_reason_for_train(primary_workflow))
            return operator_plan(
              "operator_review_runaway_protected_train",
              held,
              preconditions: { work_unit_kind: primary_workflow.work_unit&.kind, runaway_hold: true }
            )
          end

          automatic_plan(
            "rebuild_merge_train",
            primary_workflow,
            "This WorkUnit's retry policy rebuilds the attempt rather than replaying non-idempotent work.",
            execution_steps: [ "RetryFailedStepEnqueuer.call" ],
            preconditions: {
              work_unit_kind: primary_workflow.work_unit&.kind,
              trigger_kind: primary_workflow.trigger_kind,
              rebuild_path_available: true
            }
          )
        end

        def runaway_hold_reason_for_train(workflow)
          train_id = workflow&.artifact("merge_train_id")
          return nil if train_id.blank?

          train = MergeTrain.find_by(id: train_id)
          return nil unless train

          MergeTrains::RunawayHold.reason_for(train.member_jobs)
        end

        def active_runtime_work_for_job?(job)
          WorkUnits::TerminalWorkflowSync.for_job(job)
          job.reload.active_runtime_work?
        end

        def work_definition_for(workflow)
          workflow.work_definition
        rescue WorkDefinitions::UnknownKind
          nil
        end

        def retry_after_for_retryable_failure
          return issue.retry_after if issue.retry_after

          run = primary_run
          quota_reset = ProviderQuotaReset.retry_after_for_run(run, now: now)
          return quota_reset if provider_reset_aware_classification? && quota_reset

          reset_at = run&.user&.gh_rate_limit_reset_at
          if classification&.classification == "rate_limited" && reset_at&.future?
            reset_at
          else
            now + retry_backoff_for(attempt_number_for_retryable_failure(run), retry_classification_for(run))
          end
        end

        def provider_reset_aware_classification?
          classification&.classification.in?([ "rate_limited", ProviderUsageLimit::CLASSIFICATION ])
        end

        def attempt_number_for_retryable_failure(run)
          retry_classification = retry_classification_for(run)
          agent_provider = run.agent_provider.presence || run.workflow&.agent_provider
          return nil if agent_provider.blank?

          RepairLadderCursor.next_attempt_number(
            job: run.job,
            agent_provider: agent_provider,
            problem_code: retry_classification
          )
        end

        def retry_classification_for(run)
          classification&.classification || run.agent_outcome.to_s.presence || "unknown"
        end

        def retry_backoff_for(attempt_number, retry_classification = nil)
          AutoRetryAttempt.backoff_for(retry_classification, attempt_number)
        end
      end

      class Default < Base; end

      class QueuedRunWithoutQueueClaim < Base
        def plan
          automatic_plan(
            "reenqueue_run",
            primary_run,
            "The Run is queued without a SolidQueue job, so the narrowest repair is to enqueue the same Run again.",
            execution_steps: [ "Run#reenqueue!" ],
            preconditions: { run_state: "queued", workflow_state: %w[queued running], no_active_queue_claim: true }
          )
        end
      end

      class QueuedRunSolidQueueFailedExecution < Base
        def plan
          automatic_plan(
            "reenqueue_run",
            primary_run,
            "The Run is queued but its SolidQueue execution failed, so the narrowest repair is to enqueue the same persisted Run again.",
            execution_steps: [ "Run#reenqueue!" ],
            preconditions: { run_state: "queued", workflow_state: %w[queued running], queue_execution_failed: true }
          )
        end
      end

      class AgentBlockedWorkflowDependenciesSatisfied < Base
        def plan
          automatic_plan(
            "retry_agent_blocked_workflow",
            primary_workflow,
            "The agent's blocker was answered with dependencies that are now satisfied; retry the blocked Workflow.",
            execution_steps: [ "RetryWorkflowEnqueuer.call" ],
            preconditions: { workflow_state: "blocked", cannot_proceed: true, added_dependencies_satisfied: true }
          )
        end
      end

      class QueuedGraderStarvingFailedCollect < Base
        def plan
          automatic_plan(
            "cancel_starved_grader",
            primary_run,
            "A required sibling grader already failed, so this never-started grader cannot change the verdict; cancel it so grader_collect can fail and the repair loop start.",
            execution_steps: [ "Run#cancel_without_step_cascade!", "Step#cancel! (cascade suppressed)", "StepDispatcher.advance_from" ],
            preconditions: { run_state: "queued", step_kind: "grader", workflow_state: "running", failed_required_sibling: true }
          )
        end
      end

      class QueuedRunRepeatedQueueExecutionFailure < Base
        def plan
          automatic_plan(
            "fail_run_after_repeated_queue_failure",
            primary_run,
            "The Run's RunJob keeps crashing before the Run starts, so re-enqueueing only loops; fail the Run with the crash and let the normal retry path decide.",
            execution_steps: [ "RunDiagnostic(run_job_crashed)", "Run#fail!" ],
            preconditions: { run_state: "queued", workflow_state: %w[queued running], repeated_queue_execution_failure: true,
                             failed_executions: issue.evidence["failed_executions"] }
          )
        end
      end

      class QueuedRunWithOrphanedQueueJob < Base
        def plan
          automatic_plan(
            "reenqueue_run",
            primary_run,
            "The Run's SolidQueue job has no execution row, so no worker can claim it and the " \
            "narrowest repair is to enqueue the same persisted Run again.",
            execution_steps: [ "Run#reenqueue!" ],
            preconditions: { run_state: "queued", workflow_state: %w[queued running], queue_job_orphaned: true }
          )
        end
      end

      class QueuedRunWithWedgedQueueClaim < Base
        def plan
          automatic_plan(
            "reenqueue_run",
            primary_run,
            "The Run's SolidQueue job has been claimed for hours without the Run ever starting, " \
            "so the narrowest repair is to enqueue the same persisted Run again.",
            execution_steps: [ "Run#reenqueue!" ],
            preconditions: { run_state: "queued", workflow_state: %w[queued running], queue_claim_wedged: true }
          )
        end
      end

      class StalledClassifierPendingJob < Base
        def plan
          automatic_plan(
            "reclassify_stalled_intake",
            primary_job,
            "The Job is still waiting on intake classification past the stale-work threshold, " \
            "so re-enqueue the classifier through its concurrency-locked job.",
            execution_steps: [ "ClassifyIssueJob.enqueue_for_job!" ],
            preconditions: {
              job_state: "triaging",
              triaging_reason: %w[classifier_pending classifier_uncertain],
              classifier_attempts_below_limit: true
            }
          )
        end
      end

      class QueuedRunHostAdmissionDeferralBudgetExhausted < Base
        def plan
          automatic_plan(
            "reenqueue_run",
            primary_run,
            "The Run exhausted its pinned host-admission deferral budget, so the narrowest repair is to drop stale affinity and enqueue it again.",
            execution_steps: [ "Workflow#clear_worker_affinity", "Run#reenqueue!" ],
            preconditions: { run_state: "queued", workflow_state: %w[queued running], host_admission_deferral_budget_exhausted: true }
          )
        end
      end

      class QueuedRunInHealthyReenqueueLoop < Base
        def plan
          automatic_plan(
            "reenqueue_run",
            primary_run,
            "The Run is repeatedly receiving healthy queue jobs without leaving queued, so the narrowest repair is to drop stale affinity and enqueue it again.",
            execution_steps: [ "Workflow#clear_worker_affinity", "Run#reenqueue!" ],
            preconditions: { run_state: "queued", workflow_state: %w[queued running], healthy_reenqueue_loop: true }
          )
        end
      end

      class QueuedRunOnDeadResumeQueue < Base
        def plan
          automatic_plan(
            "reenqueue_run",
            primary_run,
            "The Run is ready on a dead storage-affinity resume queue, so re-enqueueing routes it to the normal queue or a live worker.",
            execution_steps: [ "Recheck ready execution and queue consumer", "Workflow#clear_worker_affinity", "Run#reenqueue!" ],
            preconditions: {
              run_state: "queued",
              workflow_state: %w[queued running],
              queue_execution_ready: true,
              resume_worker_live: false
            }
          )
        end
      end

      class QueuedRunStaleQueueClaim < Base
        def plan
          waiting_plan(
            "diagnose_queue_starvation",
            "The Run still has a queue claim, so duplicating it could execute the same work twice.",
            preconditions: { queue_claim_present: true, worker_heartbeat_stale: true }
          )
        end
      end

      class ActiveRunOnTerminalStep < Base
        def plan
          automatic_plan(
            "skip_obsolete_run",
            primary_run,
            "The Step is already terminal, so the active Run is obsolete and should be skipped instead of re-enqueued.",
            execution_steps: [ "Run#skip!" ],
            preconditions: {
              run_state: %w[queued running],
              step_state: issue.evidence["step_state"],
              step_terminal: true
            }
          )
        end
      end

      class QueuedGraderCollectCachedFailure < Base
        def plan
          automatic_plan(
            "mark_cached_grader_collect_failed",
            primary_run,
            "The required grader conclusion is already cached failed for the current commit and fingerprint, so mark this grader_collect Run failed instead of replaying known deterministic work.",
            execution_steps: [ "Run#fail!(agent_outcome: grader_failure)" ],
            preconditions: {
              run_state: "queued",
              step_kind: "grader_collect",
              grader_conclusion_cached_failed: true,
              commit_sha: issue.evidence["grade_plan_head_sha"],
              grader_fingerprint: issue.evidence["grade_plan_fingerprint"]
            }
          )
        end
      end

      class ReopenedWorkflowStrandedByCleanup < Base
        def plan
          automatic_plan(
            "revive_cleanup_cancelled_step",
            primary_step,
            "The workflow was reopened after a failure, but a Step its failure cleanup cancelled mid-run was never revived, so revive it and resume the workflow from it.",
            execution_steps: [ "Step#update_columns (revive)", "WorkUnits::DeferredPhaseResume.call" ],
            preconditions: { workflow_state: "running", step_state: "cancelled", no_active_runs: true }
          )
        end
      end

      class QueuedStepWithoutRun < Base
        def plan
          # The resume immediately needs the workflow's workspace, so resuming
          # into one the same pass just reported missing cannot do anything but
          # fail. When a power cut took three compute nodes down, this plan
          # fired every ~30 seconds for four hours at a machine that was
          # switched off -- re-enqueueing a RunJob that bailed instantly each
          # time -- while `workspace_missing`, raised in the same pass from the
          # same evidence, waited for an operator.
          #
          # Waiting is the honest plan, and it is not a dead end: the condition
          # cleared by itself when the nodes came back and the Run then started
          # on its own.
          if workspace_missing_for_primary_workflow?
            return waiting_plan(
              "wait_for_workspace_to_return",
              "The queued Step has no Run, and this pass also reported this workflow's workspace missing, " \
              "so resuming the phase would only fail until the workspace is back."
            )
          end

          automatic_plan(
            "resume_queued_step",
            primary_step,
            "The previous Step succeeded but the handoff did not create a Run on the queued Step, so resume that workflow phase through the dispatcher.",
            execution_steps: [ "WorkUnits::DeferredPhaseResume.call" ],
            preconditions: {
              workflow_state: "running",
              step_state: "queued",
              step_has_no_runs: true,
              upstream_handoff_ready: true
            }
          )
        end
      end

      class QueuedRunBeforeRequiredReviewBarrier < Base
        def plan
          automatic_plan(
            "cancel_unsafe_review_barrier_run",
            primary_run,
            "The Run has not started and its required immutable-HEAD review barrier is unresolved.",
            execution_steps: [ "Persist non-cascading Run cancellation", "Workflow#set_artifact!" ],
            preconditions: {
              run_state: "queued",
              required_review_head_unresolved: true
            }
          )
        end
      end

      class CancelledRetryUntilBarrierBlockingTail < Base
        def plan
          automatic_plan(
            "reopen_cancelled_retry_until_barrier",
            Step.find_by(id: issue.evidence["barrier_step_id"]) || primary_step,
            "The workflow tail is queued behind a cancelled retry-until barrier; rerun the barrier so the loop reaches an explicit pass/fail outcome.",
            execution_steps: [ "StepDispatcher.create_run_and_enqueue" ],
            preconditions: {
              workflow_state: "running",
              barrier_step_id: issue.evidence["barrier_step_id"],
              barrier_step_state: "cancelled",
              barrier_has_no_runs: true,
              blocked_step_id: issue.evidence["step_id"]
            }
          )
        end
      end

      class SucceededReviewLoopNeedsWorkWithoutRepair < Base
        def plan
          automatic_plan(
            "resume_review_loop_repair",
            primary_step,
            "The review Step succeeded with a needs-work verdict, but the dispatcher handoff never materialized its mandatory repair iteration.",
            execution_steps: [ "StepDispatcher.advance_from" ],
            preconditions: {
              workflow_state: "running",
              step_state: "succeeded",
              step_kind: issue.evidence["step_kind"],
              verdict: issue.evidence["verdict"],
              loop_id: issue.evidence["loop_id"],
              next_iteration_missing: issue.evidence["next_iteration"]
            }
          )
        end
      end

      class StaleAutoRetryWorkflow < Base
        def plan
          automatic_plan(
            "cancel_stale_auto_retry_workflow",
            primary_workflow,
            "The auto-retry workflow was created from a failure that a newer successful workflow already superseded.",
            execution_steps: [ "Workflow#cancel!", "WorkUnit#preempt!", "WorkIntent#cancel!" ],
            preconditions: {
              workflow_state: "queued",
              trigger_kind: "retry",
              auto_retry_attempt_id: issue.evidence["auto_retry_attempt_id"],
              source_workflow_id: issue.evidence["source_workflow_id"],
              job_state: issue.evidence["job_state"]
            }
          )
        end
      end

      class RunsPaused < Base
        def plan
          waiting_plan(
            "wait_for_queue_resume",
            "The Run queue is paused, so re-enqueueing would not make progress and may obscure the operator pause."
          )
        end
      end

      class RunningRunWithoutLiveWorkerEvidence < Base
        def plan
          unless issue.safe_to_auto_repair
            return operator_plan(
              "capture_run_diagnostics",
              "The Run has not crossed the stale-heartbeat threshold yet."
            )
          end

          return resume_worker_died if primary_step&.agentic? && primary_run&.provider_session_metadata.present?
          return retry_step_after_worker_died if workspace_available?
          return retry_workflow_after_worker_died if retry_whole_workflow_safe?

          fail_worker_died_without_retry
        end

        private

        # The heartbeat this plan judged stale. MarkWorkerDied skips once the
        # Run has heartbeated past it (F178).
        def observed_heartbeat_at
          primary_run&.last_heartbeat_at&.iso8601(6)
        end

        def fail_worker_died_without_retry
          automatic_plan(
            "mark_worker_died",
            primary_run,
            "The worker is stale and the Run is safely fail-able, but no automatic retry path is currently available. " \
              "Failing the Run releases it from running and leaves follow-up to normal terminal-state reconciliation or operator review.",
            execution_steps: [ "Run#fail!(agent_outcome: worker_died)" ],
            preconditions: {
              run_state: "running",
              observed_heartbeat_at: observed_heartbeat_at,
              no_retry_path_available: true,
              retry_budget_available: retry_budget_available?
            }
          )
        end

        def resume_worker_died
          return fail_worker_died_without_retry unless retry_budget_available?

          automatic_plan(
            "mark_worker_died_and_resume_failed_step",
            primary_run,
            "The worker is stale and the agent session was captured, so resuming the same failed step is the narrowest repair.",
            execution_steps: [ "Run#fail!(agent_outcome: worker_died)", "ResumeWorkflowEnqueuer.call" ],
            preconditions: { run_state: "running", observed_heartbeat_at: observed_heartbeat_at, step_agentic: true, session_available: true, retry_budget_available: true }
          )
        end

        def retry_step_after_worker_died
          return fail_worker_died_without_retry unless retry_budget_available?

          automatic_plan(
            "mark_worker_died_and_retry_failed_step",
            primary_run,
            "The worker is stale and the workflow workspace is still available, " \
              "so retrying the failed step is narrower than starting over.",
            execution_steps: [ "Run#fail!(agent_outcome: worker_died)", "RetryFailedStepEnqueuer.call" ],
            preconditions: { run_state: "running", observed_heartbeat_at: observed_heartbeat_at, workspace_available: true, retry_budget_available: true }
          )
        end

        def retry_workflow_after_worker_died
          return fail_worker_died_without_retry unless retry_budget_available?

          automatic_plan(
            "mark_worker_died_and_retry_workflow",
            primary_run,
            "The worker is stale and the workflow can safely be recreated because the same-workspace retry path is unavailable.",
            execution_steps: [ "Run#fail!(agent_outcome: worker_died)", "RetryWorkflowEnqueuer.call" ],
            preconditions: { run_state: "running", observed_heartbeat_at: observed_heartbeat_at, retry_workflow_safe: true, retry_budget_available: true }
          )
        end
      end

      class RunningStepWithTerminalRuns < Base
        def plan
          automatic_plan(
            "reconcile_step_from_terminal_run",
            primary_step,
            "The Step is still running, but all of its Runs are terminal. Reconcile the Step to the latest terminal Run outcome so normal workflow dispatch can continue.",
            execution_steps: [ "Step#succeed! / Step#fail! / Step#cancel! from latest terminal Run" ],
            preconditions: {
              step_state: "running",
              all_runs_terminal: true,
              terminal_run_id: issue.evidence["terminal_run_id"],
              terminal_run_state: issue.evidence["terminal_run_state"]
            }
          )
        end
      end

      class RunningWorkflowWithFailedStep < Base
        def plan
          if issue.recommended_repair_action == "continue_loop_iteration_from_failed_step"
            return automatic_plan(
              "continue_loop_iteration_from_failed_step",
              primary_step,
              "The Workflow has a failed loop-iteration Step, but the retry loop still has budget remaining, so continue with the next repair-and-check iteration.",
              execution_steps: [ "StepDispatcher.fail_from(failed_step)" ],
              preconditions: {
                workflow_state: "running",
                failed_step_id: issue.evidence["failed_step_id"],
                failed_step_kind: issue.evidence["failed_step_kind"],
                failed_step_iteration: issue.evidence["failed_step_iteration"],
                loop_iteration_budget_remaining: true,
                no_active_runs: true,
                no_running_steps: true
              }
            )
          end

          automatic_plan(
            "fail_workflow_from_failed_step",
            primary_workflow,
            "The Workflow is still running even though one of its Steps failed, so replay the failure cascade the lost dispatch would have run: advance, retry, try branch, or fail the Workflow.",
            execution_steps: [ "StepDispatcher.fail_from(failed_step)" ],
            preconditions: {
              workflow_state: "running",
              failed_step_id: issue.evidence["failed_step_id"],
              no_active_runs: true,
              no_running_steps: true
            }
          )
        end
      end

      class QueuedWorkflowWithFailedStep < Base
        def plan
          if issue.recommended_repair_action == "continue_loop_iteration_from_failed_step"
            return automatic_plan(
              "continue_loop_iteration_from_failed_step",
              primary_step,
              "The Workflow has a failed loop-iteration Step, but the retry loop still has budget remaining, so continue with the next repair-and-check iteration.",
              execution_steps: [ "StepDispatcher.fail_from(failed_step)" ],
              preconditions: {
                workflow_state: "queued",
                failed_step_id: issue.evidence["failed_step_id"],
                failed_step_kind: issue.evidence["failed_step_kind"],
                failed_step_iteration: issue.evidence["failed_step_iteration"],
                loop_iteration_budget_remaining: true,
                no_active_runs: true,
                no_running_steps: true
              }
            )
          end

          automatic_plan(
            "fail_workflow_from_failed_step",
            primary_workflow,
            "The Workflow is still queued even though one of its Steps failed, so replay the failure cascade the lost dispatch would have run: advance, retry, try branch, or fail the Workflow.",
            execution_steps: [ "StepDispatcher.fail_from(failed_step)" ],
            preconditions: {
              workflow_state: "queued",
              failed_step_id: issue.evidence["failed_step_id"],
              no_active_runs: true,
              no_running_steps: true
            }
          )
        end
      end

      class ClosedJobActiveRuntimeWork < Base
        def plan
          automatic_plan(
            "cancel_workflow_for_closed_job",
            primary_workflow,
            "The parent Job is closed, so any queued or running Workflow under it should be cancelled instead of continuing work.",
            execution_steps: [ "Workflow#cancel!", "WorkUnit#preempt!" ],
            preconditions: {
              job_state: "closed",
              workflow_state: %w[queued running],
              job_closure_reason: issue.evidence["job_closure_reason"]
            }
          )
        end
      end

      class LandedJobOpenSourceIssue < Base
        def plan
          automatic_plan(
            "close_landed_job_source_issue",
            primary_job,
            "The Job has final landing evidence, so reconcile its source issue with GitHub and close it if it is still open.",
            execution_steps: [ "LandedSourceIssueCloser.call" ],
            preconditions: {
              job_state: "closed",
              job_kind: "issue",
              issue_number: issue.evidence["issue_number"],
              landed_sha: issue.evidence["landed_sha"],
              closure_reason: issue.evidence["closure_reason"]
            }
          )
        end
      end

      class ClosedJobActiveWorkUnit < Base
        def plan
          automatic_plan(
            "finish_work_unit_for_closed_job",
            primary_work_unit,
            "The parent Job is closed and this job-scoped WorkUnit has no Workflow attached, so cancel the stale runtime ownership and release its locks.",
            execution_steps: [ "WorkUnit#preempt!(job_closed)" ],
            preconditions: {
              job_state: "closed",
              job_closure_reason: issue.evidence["job_closure_reason"],
              work_unit_state: %w[queued blocked running],
              work_unit_scope_type: "job",
              work_unit_scope_id: issue.evidence["job_id"],
              workflow_id: nil,
              active_lock_ids: issue.evidence["active_lock_ids"],
              active_lock_keys: issue.evidence["active_lock_keys"]
            }
          )
        end
      end

      class ClosedJobRequestedWorkIntent < Base
        def plan
          automatic_plan(
            "cancel_work_intent_for_closed_job",
            primary_work_intent,
            "The parent Job is closed and no active WorkUnit remains, so this requested desired work is obsolete.",
            execution_steps: [ "WorkIntent#cancel!" ],
            preconditions: {
              job_state: "closed",
              job_closure_reason: issue.evidence["job_closure_reason"],
              work_intent_state: %w[requested waiting],
              terminal_work_unit_ids: issue.evidence["terminal_work_unit_ids"]
            }
          )
        end
      end

      class SupersededActiveRuntimeWork < Base
        def plan
          automatic_plan(
            "cancel_superseded_active_workflow",
            primary_workflow,
            "A newer active WorkUnit-owned Workflow exists for the same Job, so cancel the older active Workflow and its active descendants without changing the Job state.",
            execution_steps: [ "Workflow#cancel!" ],
            preconditions: {
              workflow_state: %w[queued running],
              keeper_workflow_id: issue.evidence["keeper_workflow_id"],
              keeper_trigger_kind: issue.evidence["keeper_trigger_kind"],
              keeper_workflow_state: issue.evidence["keeper_workflow_state"],
              cancelled_reason: Workflow::SUPERSEDED_BY_NEWER_WORKFLOW_REASON
            }
          )
        end
      end

      class EpicWorkflowConflict < Base
        def plan
          automatic_plan(
            "cancel_epic_workflow_conflict",
            primary_workflow,
            "Only one Epic-wide workflow may be active for an Epic, and it blocks ordinary Job workflows for all child Jobs. Cancel the conflicting Workflow and keep the older Epic-wide Workflow running.",
            execution_steps: [ "Workflow#cancel!" ],
            preconditions: {
              workflow_state: %w[queued running],
              epic_id: issue.evidence["epic_id"],
              keeper_workflow_id: issue.evidence["keeper_workflow_id"],
              keeper_trigger_kind: issue.evidence["keeper_trigger_kind"],
              conflicting_trigger_kind: issue.evidence["conflicting_trigger_kind"]
            }
          )
        end
      end

      class RetryableRunFailure < Base
        def self.action_for_plan(plan:, delayed_provider_retry:, retry_budget_available:, retry_whole_workflow_safe:,
                                 branch_rewritten:, session_available:, workspace_available:)
          return :operator_review_retryable_failure unless plan.automatic?
          return :rebuild_work_unit if plan.recommended_action == "rebuild_unit"
          return :retry_budget_exhausted_plan unless retry_budget_available
          return :schedule_delayed_provider_retry if plan.recommended_action == "wait" && delayed_provider_retry
          return :retry_workflow if plan.recommended_action == "fresh_implementation" && retry_whole_workflow_safe
          unless branch_rewritten
            return :resume_failed_step if plan.recommended_action == "resume" && session_available
            if plan.recommended_action.in?(%w[retry_fresh_session rerun_unchanged restart_grade_loop run_branch]) && workspace_available
              return :retry_failed_step
            end
          end
          return :retry_workflow if retry_whole_workflow_safe

          :operator_review_retryable_failure
        end

        def plan
          ladder_plan { declared_plan }
        end

        def declared_plan
          send(policy_action)
        end

        private

        def policy_action
          plan = Recovery::Plan.for(primary_workflow, step: primary_step, run: primary_run)
          self.class.action_for_plan(
            plan:,
            delayed_provider_retry: delayed_provider_retry?,
            retry_budget_available: retry_budget_available?,
            retry_whole_workflow_safe: retry_whole_workflow_safe?,
            branch_rewritten: branch_rewritten?,
            session_available: primary_run&.provider_session_metadata.present?,
            workspace_available: workspace_available?
          )
        end

        def schedule_delayed_provider_retry
          automatic_plan(
            "schedule_retry_after_rate_limit",
            primary_run,
            "The failed Run is rate-limited, so retry must wait for the reset/backoff window.",
            execution_steps: [ "AutoRetryAttempt.create!", "AutoRetryJob.perform_later" ],
            preconditions: {
              run_state: "failed",
              classification: classification&.classification,
              retry_budget_available: retry_budget_available?
            },
            retry_after: retry_after_for_retryable_failure
          )
        end

        def operator_review_retryable_failure
          operator_plan(
            "operator_review_retryable_failure",
            "The failure is retryable, but the available step/workflow context is not safe for automatic repair."
          )
        end

        def branch_rewritten?
          AutoRetryAttempt.branch_rewritten_since?(primary_run&.job, primary_run)
        end

        def delayed_provider_retry?
          classification&.classification.in?([ "rate_limited", ProviderUsageLimit::CLASSIFICATION ])
        end

        def resume_failed_step
          return retry_budget_exhausted_plan unless retry_budget_available?

          automatic_plan(
            "resume_failed_step",
            primary_run,
            "The failed agentic Run has a captured session, so resuming preserves the most context.",
            execution_steps: [ "ResumeWorkflowEnqueuer.call" ],
            preconditions: { run_state: "failed", session_available: true, retry_budget_available: true },
            retry_after: retry_after_for_retryable_failure
          )
        end

        def retry_failed_step
          return retry_budget_exhausted_plan unless retry_budget_available?

          automatic_plan(
            "retry_failed_step",
            primary_workflow,
            "The failed step is deterministic and idempotent with the workspace still present.",
            execution_steps: [ "RetryFailedStepEnqueuer.call" ],
            preconditions: {
              workflow_retry_available: primary_workflow&.retry_available?,
              workspace_available: true,
              step_repair_semantics: step_kind&.repair_semantics,
              retry_budget_available: true
            },
            retry_after: retry_after_for_retryable_failure
          )
        end

        def retry_workflow
          return retry_budget_exhausted_plan unless retry_budget_available?

          automatic_plan(
            "retry_workflow",
            primary_workflow,
            "The failed workflow can be retried as a new workflow and has no active Runs.",
            execution_steps: [ "RetryWorkflowEnqueuer.call" ],
            preconditions: { retry_workflow_safe: true, retry_budget_available: true },
            retry_after: retry_after_for_retryable_failure
          )
        end
      end

      class StrandedStackedPublication < Base
        def plan
          automatic_plan(
            "redrive_stacked_publication",
            primary_run,
            "The stacked Job has no PR and its pr_open failed on the stack base barrier; re-drive pr_open so the " \
            "replay onto the parent runs again and a failed validation takes the repair branch.",
            execution_steps: [ "StackedPublicationRedrive.call", "RetryFailedStepEnqueuer.call" ],
            preconditions: {
              run_state: "failed",
              step_kind: "pr_open",
              pr_number: nil,
              reason: issue.evidence["reason"] || issue.evidence[:reason]
            }
          )
        end
      end

      class NonretryableSemanticGitFailure < Base
        def plan
          ladder_plan { declared_plan }
        end

        def declared_plan
          if rebuild_unit_retry?
            return retry_budget_exhausted_plan if RelaunchCircuit.new(primary_workflow, RelaunchCircuit.problem(primary_run)).open?
            return rebuild_work_unit
          end

          operator_plan(
            "operator_review_nonretryable_failure",
            "The failure is semantic, git-related, or otherwise nonretryable; automatic retry risks repeating or duplicating unsafe work.",
            preconditions: { classification: classification&.classification, step_repair_semantics: step_kind&.repair_semantics }
          )
        end
      end

      class RepeatedFailureCircuitOpen < Base
        def plan
          operator_plan(
            "operator_review_repeated_failure_circuit",
            "The same exception fingerprint has exhausted the automatic repeat-failure circuit; a deploy, code fix, or operator decision is required before retrying.",
            preconditions: {
              fingerprint: issue.evidence["fingerprint"],
              app_revision: issue.evidence["app_revision"],
              streak_count: issue.evidence["streak_count"],
              threshold: issue.evidence["threshold"]
            }
          )
        end
      end

      class BranchDivergedPrOpen < Base
        def plan
          return retry_budget_exhausted_plan unless retry_budget_available?

          automatic_plan(
            "retry_workflow",
            primary_workflow,
            "The PR branch moved before pr_open could push; retrying from the current PR branch preserves the protected remote head.",
            execution_steps: [ "RetryWorkflowEnqueuer.call" ],
            preconditions: {
              classification: classification&.classification,
              # The retry starts from the current PR branch, so it need not
              # still be at the head recorded when pr_open failed.
              current_pr_head_matches_divergence: current_pr_head_matches_divergence?,
              retry_budget_available: true
            }
          )
        end

        private

        def current_pr_head_matches_divergence?
          recorded = issue.evidence.dig("branch_divergence", "remote_sha")
          recorded.present? && recorded == issue.evidence["current_pr_head_sha"]
        end
      end

      class StaleBranchDivergedWorkflow < Base
        def plan
          automatic_plan(
            "discard_superseded_branch_output",
            primary_workflow,
            "The failed workflow output is stale because the current PR branch is already at the recorded remote head.",
            execution_steps: [ "BranchDivergenceRecovery.discard_superseded!" ],
            preconditions: {
              classification: classification&.classification,
              current_pr_head_matches_divergence: true
            }
          )
        end
      end

      class QueuedWorkflowWithoutFirstRun < Base
        def plan
          if issue.recommended_repair_action == "cancel_superseded_ci_repair"
            return automatic_plan(
              "cancel_superseded_ci_repair",
              primary_workflow,
              if WorkUnits::Gates::CiRepairSafety::BEHIND_BASE_BLOCK_KINDS.include?(issue.evidence["ci_repair_block_kind"])
                "The CI repair is blocked because its branch is behind base; only a rebase clears that, and a rebase preempts the repair, so it can never run as dispatched."
              else
                "The CI repair was blocked on a base SHA that is no longer the Job's current base, so no future health check can make this workflow meaningful."
              end,
              execution_steps: [ "WorkUnits::WorkflowCancellation.cancel!" ],
              preconditions: {
                workflow_state: "queued",
                work_unit_kind: "ci_failure",
                start_blocked_reason: WorkUnits::Gates::CiRepairSafety::REASON,
                start_blocked_kind: issue.evidence["ci_repair_block_kind"] || "base_not_known_healthy",
                base_sha: issue.evidence["ci_repair_base_sha"],
                current_base_sha: issue.evidence["ci_repair_current_base_sha"]
              }
            )
          end

          unless issue.safe_to_auto_repair
            return waiting_plan(
              "wait_for_start_block_to_clear",
              "The workflow is intentionally blocked before start."
            )
          end

          automatic_plan(
            "start_workflow",
            primary_workflow,
            "The workflow never created its first Run, so dispatching the first step is the narrowest repair.",
            execution_steps: [ "WorkUnits::Launcher.start!" ],
            preconditions: { workflow_state: "queued", first_step_has_no_runs: true }
          )
        end
      end

      class ResourceAdmissionStartBlock < Base
        def plan
          if issue.recommended_repair_action == "resume_deferred_phase"
            return automatic_plan(
              "resume_deferred_phase",
              primary_workflow,
              "The workflow's resource-admission phase pause is past its recheck time, so replay the phase admission gate and either resume the queued step or refresh the blocker.",
              execution_steps: [ "WorkUnits::DeferredPhaseResume.call" ],
              preconditions: {
                workflow_state: "running",
                start_blocked_reason: issue.evidence["start_blocked_reason"],
                phase_step_id: issue.evidence["phase_step_id"],
                phase_step_kind: issue.evidence["phase_step_kind"]
              }
            )
          end

          waiting_plan(
            "wait_for_resource_admission",
            "The workflow is intentionally delayed by resource admission control."
          )
        end
      end

      class StaleDependencyStartBlock < Base
        def plan
          automatic_plan(
            "clear_stale_start_block_and_start_workflow",
            primary_workflow,
            "Current dependency resolution is satisfied, so the stale dependency start block can be cleared and the workflow can be dispatched.",
            execution_steps: [ "StepDispatcher.clear_start_blocked!", "WorkUnits::Launcher.start!" ],
            preconditions: {
              workflow_state: "queued",
              start_blocked_reason: issue.evidence["start_blocked_reason"],
              unsatisfied_dependencies: []
            }
          )
        end
      end

      class LandingStartBlocked < Base
        def plan
          if issue.recommended_repair_action == "release_landing_slot_for_main_repair"
            return automatic_plan(
              "release_landing_slot_for_main_repair",
              primary_workflow,
              "A main-branch repair Job is eligible, so the blocked landing workflow should release the repository slot and let the repair land.",
              execution_steps: [ "LandingQueueProcessor.try_land!" ],
              preconditions: {
                job_state: "landing",
                workflow_state: "queued",
                landing_workflow: true,
                first_step_has_no_runs: true,
                start_blocked_reason: StepDispatcher::MAIN_HEALTH_BLOCK_REASON,
                repair_job_id: issue.evidence["main_repair_job_id"]
              }
            )
          end

          unless issue.safe_to_auto_repair
            return waiting_plan(
              "wait_for_landing_start_block_to_clear",
              "The landing workflow is intentionally delayed before start and should remain in the landing queue until its retry time.",
              target: primary_workflow,
              preconditions: {
                job_state: "landing",
                workflow_state: "queued",
                landing_workflow: true,
                first_step_has_no_runs: true,
                start_blocked_reason_present: true
              }
            )
          end

          automatic_plan(
            "start_workflow",
            primary_workflow,
            "The landing workflow's start-block retry time has elapsed, so dispatching it lets StepDispatcher either start the first Run or refresh the current blocker.",
            execution_steps: [ "WorkUnits::Launcher.start!" ],
            preconditions: {
              job_state: "landing",
              workflow_state: "queued",
              landing_workflow: true,
              first_step_has_no_runs: true,
              start_blocked_reason_present: true
            }
          )
        end
      end

      class RunningWorkflowWithoutActiveDescendants < Base
        def plan
          unless primary_workflow&.terminal_descendant_outcome
            return operator_plan(
              "operator_review_terminal_workflow_outcome",
              "The workflow has no active descendants, but its final Step does not establish a successful or failed outcome."
            )
          end

          automatic_plan(
            "finish_workflow_from_terminal_descendants",
            primary_workflow,
            "The workflow is running with no active descendants, so its terminal state can be reconciled through the normal workflow completion path.",
            execution_steps: [ "StepDispatcher.finish_workflow!" ],
            preconditions: { workflow_state: "running", active_descendants: false }
          )
        end
      end

      class JobWorkflowStateDrift < Base
        def plan
          operator_plan(
            "operator_review_state_transition",
            "The Job and Workflow disagree about active work; an operator should choose the state transition."
          )
        end
      end

      class FailedJobActiveRepairWork < Base
        def plan
          waiting_plan(
            "monitor_active_repair_work",
            "The Job is failed, but a repair workflow is already active; wait for that work to finish before applying terminal repair.",
            target: primary_job
          )
        end
      end

      class LandingWorkJobStateDrift < Base
        def plan
          automatic_plan(
            "repair_landing_work_job_state",
            primary_job,
            "Active landing work owns this Job, so the Job must be marked landing for queue visibility and landing failure handling.",
            execution_steps: [ "Job#start_landing! or Job#repair_to_landing!" ],
            preconditions: { active_landing_work: true, job_state: issue.evidence[:job_state] || issue.evidence["job_state"] }
          )
        end
      end

      class ExternallyBlockedLandingSlot < Base
        def plan
          automatic_plan(
            "release_externally_blocked_landing_slot",
            primary_job,
            "The unit holding the landing slot is blocked on a condition only an operator can clear, so releasing the slot lets other approved Jobs land while it waits.",
            execution_steps: [ "WorkEngine::RepairExecutor::ReleaseExternallyBlockedLandingSlot" ],
            preconditions: {
              work_unit_id: issue.evidence["work_unit_id"] || issue.evidence[:work_unit_id],
              blocked_reason: issue.evidence["blocked_reason"] || issue.evidence[:blocked_reason],
              lock_keys: issue.evidence["lock_keys"] || issue.evidence[:lock_keys]
            }
          )
        end
      end

      class UrgentBlockedLandingSlot < Base
        def plan
          automatic_plan(
            "release_urgent_blocked_landing_slot",
            primary_work_unit,
            "The queued landing is blocked before its first Run by an unrelated urgent Job, so it must surrender only the repository landing slot and remain the owner of its job/Epic work.",
            execution_steps: [ "WorkEngine::RepairExecutor::ReleaseUrgentBlockedLandingSlot" ],
            preconditions: {
              workflow_id: primary_workflow&.id,
              lock_keys: issue.evidence["lock_keys"] || issue.evidence[:lock_keys],
              urgent_blocker_job_ids: Array(issue.evidence["urgent_blocker_jobs"] || issue.evidence[:urgent_blocker_jobs]).map { |job| job["id"] || job[:id] }
            }
          )
        end
      end

      class StrandedLandingJob < Base
        def plan
          automatic_plan(
            "defer_stranded_landing_job",
            primary_job,
            "Every landing unit on this Job is blocked on a condition only an operator can clear, so returning it to approved stops it reading as a landing in progress.",
            execution_steps: [ "Job#defer_landing!" ],
            preconditions: {
              job_state: issue.evidence["job_state"] || issue.evidence[:job_state],
              work_unit_ids: issue.evidence["work_unit_ids"] || issue.evidence[:work_unit_ids]
            }
          )
        end
      end

      class StaleActiveMergeTrainWithoutRuntime < Base
        def plan
          automatic_plan(
            "fail_stale_active_merge_train",
            primary_job,
            "The merge train is active only in bookkeeping; its runtime owner is terminal or gone, so failing the stale train releases the landing slot for a fresh attempt.",
            execution_steps: [ "WorkEngine::RepairExecutor::FailStaleActiveMergeTrain" ],
            preconditions: {
              merge_train_id: issue.evidence["merge_train_id"],
              state: issue.evidence["state"],
              active_workflow_ids: issue.evidence["active_workflow_ids"],
              active_work_unit_ids: issue.evidence["active_work_unit_ids"]
            }
          )
        end
      end

      class SucceededMergeTrainFailedMemberReconciliation < Base
        def plan
          automatic_plan(
            "repair_merge_train_member_reconciliation",
            primary_job,
            "The merge train already succeeded and recorded same-train implementation evidence for failed members, so closing those members is deterministic bookkeeping repair.",
            execution_steps: [ "WorkEngine::RepairExecutor::RepairMergeTrainMemberReconciliation" ],
            preconditions: {
              merge_train_id: issue.evidence["merge_train_id"],
              integration_sha: issue.evidence["integration_sha"],
              repairable_member_job_ids: issue.evidence["repairable_member_job_ids"]
            }
          )
        end
      end

      class ReleasableEpicBlockedJob < Base
        def plan
          automatic_plan(
            "release_epic_blocked_job",
            primary_job,
            "The Epic is already releasing work and this Job's dependencies are satisfied, so the stale epic block can be cleared through the normal Job wakeup path.",
            execution_steps: [ "WorkIntents::JobWakeup.call" ],
            preconditions: {
              job_state: "blocked_by_epic",
              epic_releases_jobs_for_execution: true,
              unsatisfied_dependencies: []
            }
          )
        end
      end

      class JobWithoutActiveRuntimeWork < Base
        def plan
          operator_plan(
            "operator_review_state_transition",
            "The Job is still marked active, but no queued or running WorkUnit owns work for it."
          )
        end
      end

      class LandingJobWithoutActiveRuntimeWork < Base
        def plan
          automatic_plan(
            "defer_orphaned_landing_job",
            primary_job,
            "The Job is occupying the repository landing slot without active landing work; deferring it releases the slot and lets the landing queue retry normally.",
            execution_steps: [ "Job#defer_landing!" ],
            preconditions: { job_state: "landing", active_runtime_work: false }
          )
        end
      end

      class ApprovedJobLandingStartBlocked < Base
        def plan
          automatic_plan(
            "clear_landing_start_blocker_and_wake_queue",
            primary_job,
            "The landing workflow could not start because of a transient queue/dependency gate; clear the stale marker and wake the landing queue.",
            execution_steps: [ "LandingQueueReentry.call" ],
            preconditions: {
              job_state: "approved",
              landing_failure_code: LandingFailureCode::LANDING_START_BLOCKED
            }
          )
        end
      end

      class QueuedJobAfterEpicWorkflowConflict < Base
        def plan
          automatic_plan(
            "retry_job_after_epic_workflow_conflict",
            primary_job,
            "The Epic-wide workflow that preempted this Job is gone, so start a fresh retry workflow instead of leaving the Job queued with no active work.",
            execution_steps: [ "RetryWorkflowEnqueuer.call" ],
            preconditions: {
              job_state: "queued",
              latest_workflow_state: "cancelled",
              cancelled_reason: EpicWorkflowLock::BLOCK_REASON,
              active_epic_wide_workflow: false
            }
          )
        end
      end

      class QueuedJobAfterCancelledStartBlock < Base
        def plan
          waiting_plan(
            "wait_for_cancelled_start_block_to_clear",
            "The Job's latest Workflow was cancelled while a start block was active; do not materialize another Workflow until that blocker clears.",
            target: primary_job,
            preconditions: {
              job_state: "queued",
              active_runtime_work: false,
              latest_workflow_state: "cancelled",
              start_blocked_reason: issue.evidence["start_blocked_reason"]
            }
          )
        end
      end

      class QueuedJobAfterCancelledWorkflow < Base
        def plan
          automatic_plan(
            "retry_job_after_cancelled_workflow",
            primary_job,
            "The Job is queued with no active work after an implementation Workflow was cancelled without a deliberate terminal marker, so start a fresh retry Workflow.",
            execution_steps: [ "RetryWorkflowEnqueuer.call" ],
            preconditions: {
              job_state: "queued",
              active_runtime_work: false,
              latest_workflow_state: "cancelled",
              deliberate_cancellation: false
            }
          )
        end
      end

      class UnambiguousJobStateDrift < Base
        def plan
          automatic_plan(
            "reconcile_job_state",
            primary_job,
            "The latest Workflow makes the correct Job state unambiguous, so the reconciler can apply the same transition plan as the legacy Job-state reconciler.",
            execution_steps: [ "ReconcileJobStatesJob::Plan.apply!" ],
            preconditions: {
              job_state: issue.evidence["job_state"],
              target_state: issue.evidence["target_state"],
              latest_workflow_state: issue.evidence["latest_workflow_state"]
            }
          )
        end
      end

      class ImplementedJobMissingPr < Base
        def plan
          automatic_plan(
            "fail_implemented_job_missing_pr",
            primary_job,
            "The Job is marked implemented but has no tracked PR or fork-review PR, so it is not actually reviewable; fail it so the operator can retry publication.",
            execution_steps: [ "Job#force_fail!" ],
            preconditions: {
              job_state: "implemented",
              latest_workflow_state: issue.evidence["latest_workflow_state"],
              latest_workflow_has_review_publication_step: true,
              tracked_pr_present: false
            }
          )
        end
      end

      class ApprovedJobMissingPr < Base
        def plan
          automatic_plan(
            "fail_approved_job_missing_pr",
            primary_job,
            "The Job is approved but has no tracked PR or fork-review PR, so it cannot land; fail it so it stops blocking the landing queue and can be retried.",
            execution_steps: [ "Job#force_fail!" ],
            preconditions: {
              job_state: "approved",
              tracked_pr_present: false,
              active_work: false
            }
          )
        end
      end

      class CompletedInfrastructureJob < Base
        def plan
          automatic_plan(
            "close_completed_infrastructure_job",
            primary_job,
            "Completed internal Jobs (main_grader, agent_insight, or a preflight-passed main branch repair) have no PR or operator review left, and can be closed once their latest Workflow is terminal or the Job is implemented.",
            execution_steps: [ "Job#close_with_reason!" ],
            preconditions: {
              job_kind: issue.evidence["job_kind"],
              closure_reason: issue.evidence["closure_reason"],
              latest_workflow_state: issue.evidence["latest_workflow_state"]
            }
          )
        end
      end

      class StuckMainBranchRepairJob < Base
        def plan
          operator_plan(
            "operator_review_main_branch_repair",
            "Main is still broken, but the main-branch repair Job is stuck before active runtime work starts. Review the Job state, retry/force-fail it, or create a replacement repair once the blocker is cleared.",
            target: primary_job
          )
        end
      end

      class DependencyStackStartBlock < Base
        def plan
          waiting_plan(
            "wait_for_dependency_or_stack_readiness",
            "Dependencies or stack parents are not ready, so retrying would bypass the execution gate."
          )
        end
      end

      class SerializedStartBlock < Base
        def plan
          waiting_plan(
            "wait_for_turn",
            "The workflow is waiting its turn behind serialized work (an Epic sibling, an Epic-wide workflow or an urgent Job); starting it would break that ordering."
          )
        end
      end

      class MainHealthStartBlock < Base
        def plan
          waiting_plan(
            "wait_for_main_health",
            "Main branch health is blocking start, so this should wait for the health signal to recover."
          )
        end
      end

      class MainBranchBroken < Base
        def plan
          waiting_plan(
            "wait_for_main_recovery",
            "The workflow is blocked by main-branch health, so retry should wait for the recovery signal."
          )
        end
      end

      class ResourceCongestion < Base
        def plan
          waiting_plan("wait_for_capacity", "The issue is capacity or disk pressure, not failed work; automatic retries would add load.")
        end
      end

      class RateLimit < Base
        def plan
          waiting_plan(
            "schedule_retry_after_rate_limit",
            "External health says a provider is rate-limited; retry must wait for the circuit reset."
          )
        end
      end

      class WorkspaceMissing < Base
        def plan
          automatic_plan(
            "recover_missing_workspace",
            primary_workflow,
            "Reconstruct the missing workspace from durable source evidence, or fail it into the automatic retry path.",
            execution_steps: [ "WorkflowWorkspaceRecovery" ]
          )
        end
      end

      class CheckpointBackedBlockedWorkflow < Base
        def plan
          automatic_plan(
            "refresh_base_from_blocked_checkpoint",
            primary_workflow,
            "The blocked Workflow is quiescent and its published checkpoint is verified, so recover it through the normal refresh-base admission path.",
            execution_steps: [ "BaseRefreshRetryEnqueuer.call" ],
            preconditions: {
              workflow_state: "blocked",
              checkpoint_id: issue.evidence["checkpoint_id"],
              no_active_runs: true,
              no_active_work_unit_or_locks: true
            }
          )
        end
      end

      class WorkflowWorkspacePruneRisk < Base
        def plan
          waiting_plan(
            "retry_or_archive_before_workspace_prune",
            "The failed Workflow workspace is near the retention cutoff; retry or inspect it before pruning if the local state matters."
          )
        end
      end

      class CleanupBlockedByActiveDescendants < Base
        def plan
          if issue.recommended_repair_action == "operator_review_active_descendants"
            return operator_plan(
              "operator_review_active_descendants",
              "The workflow is terminal but still has live descendant work, so cleanup must wait for or resolve that state drift first."
            )
          end

          automatic_plan(
            "cancel_terminal_workflow_active_descendants",
            primary_workflow,
            "The workflow is terminal but still has active descendant work, so cancel those stale descendants without changing the workflow outcome.",
            execution_steps: [ "Workflow#cancel_active_descendants!" ],
            preconditions: {
              workflow_state: %w[succeeded failed cancelled blocked],
              active_step_ids: issue.evidence["active_step_ids"],
              active_run_ids: issue.evidence["active_run_ids"]
            }
          )
        end
      end

      class TerminalWorkUnitActiveLocks < Base
        def plan
          automatic_plan(
            "release_terminal_work_unit_locks",
            primary_work_unit,
            "The WorkUnit is terminal but still owns active locks, so release those stale locks without changing the terminal outcome.",
            execution_steps: [ "WorkUnitLock#release!" ],
            preconditions: {
              work_unit_state: %w[succeeded failed cancelled],
              operation: "release_lock",
              active_lock_ids: issue.evidence["active_lock_ids"],
              active_lock_keys: issue.evidence["active_lock_keys"]
            }
          )
        end
      end

      class ActiveWorkUnitTerminalWorkflowLocks < Base
        def plan
          operator_plan(
            "retire_terminal_work_unit",
            "Retire the active WorkUnit attached to a terminal Workflow after confirming it has no queued or running Runs."
          )
        end
      end

      class TerminalWorkUnitActiveChildren < Base
        def plan
          automatic_plan(
            "cancel_terminal_work_unit_active_children",
            primary_work_unit,
            "The parent WorkUnit is terminal but child runtime work is still active, so cancel the children without changing the parent outcome.",
            execution_steps: [ "Workflow#cancel!", "WorkUnit#mark_terminal!(cancelled)" ],
            preconditions: {
              parent_work_unit_state: %w[succeeded failed cancelled],
              child_work_unit_ids: issue.evidence["child_work_unit_ids"]
            }
          )
        end
      end

      class ActiveWorkUnitWithoutWorkflow < Base
        def plan
          automatic_plan(
            "cancel_active_work_unit_without_workflow",
            primary_work_unit,
            "The WorkUnit has no Workflow attached, so it cannot execute; cancel the empty attempt and release any locks so the Intent can be scheduled again.",
            execution_steps: [ "WorkUnit#preempt!(missing_workflow)" ],
            preconditions: {
              work_unit_state: %w[queued blocked running],
              workflow_id: nil,
              active_lock_ids: issue.evidence["active_lock_ids"],
              active_lock_keys: issue.evidence["active_lock_keys"]
            }
          )
        end
      end

      class WaitingWorkIntentReadyForRecheck < Base
        def plan
          automatic_plan(
            "recheck_waiting_work_intent",
            primary_work_intent,
            "The Intent is waiting but its gates now pass, so re-run the Intent scheduler to clear the managed wait.",
            execution_steps: [ "WorkIntents::Scheduler.evaluate!" ],
            preconditions: {
              work_intent_state: "waiting",
              wait_reason: issue.evidence["wait_reason"]
            }
          )
        end
      end

      class WaitingWorkIntentWithActiveUnit < Base
        def plan
          automatic_plan(
            "clear_waiting_work_intent_active_unit",
            primary_work_intent,
            "The Intent still says it is waiting, but active WorkUnits already exist; clear the stale wait so intent state matches runtime ownership.",
            execution_steps: [ "WorkIntent#request!" ],
            preconditions: {
              work_intent_state: "waiting",
              active_work_unit_ids: issue.evidence["active_work_unit_ids"]
            }
          )
        end
      end

      class StaleProviderBlockedWorkUnit < Base
        def plan
          automatic_plan(
            "relaunch_stale_provider_blocked_work_unit",
            primary_work_unit,
            "The WorkUnit is blocked on a provider that no longer matches the Job's resolved provider, so cancel the stale attempt and relaunch the persisted Intent.",
            execution_steps: [ "Workflow#cancel!(provider_changed)", "WorkIntents::Scheduler.start_ready!" ],
            preconditions: {
              work_unit_state: "blocked",
              blocked_reason: "provider_availability",
              previous_provider: issue.evidence["previous_provider"],
              desired_provider: issue.evidence["desired_provider"]
            }
          )
        end
      end

      class RequestedWorkIntentWithoutActiveUnit < Base
        def plan
          automatic_plan(
            "launch_requested_work_intent",
            primary_work_intent,
            "The Intent is requested and its gates pass, but no active WorkUnit exists; instantiate a fresh Unit/Workflow for the persisted desired work.",
            execution_steps: [ "WorkIntents::Scheduler.start_ready!" ],
            preconditions: {
              work_intent_state: "requested",
              scope_type: issue.evidence["scope_type"],
              scope_id: issue.evidence["scope_id"],
              representative_job_id: issue.evidence["representative_job_id"],
              member_job_ids: issue.evidence["member_job_ids"],
              active_work_unit_ids: []
            }
          )
        end
      end

      class DispatcherOwnedWorkIntentWithoutActiveUnit < Base
        def plan
          automatic_plan(
            "wake_dispatcher_for_requested_work_intent",
            primary_work_intent,
            "The Intent is requested and ready, but this work kind is owned by a domain dispatcher; wake that dispatcher instead of launching a Workflow directly.",
            execution_steps: [ "LandingQueueProcessorJob.perform_later" ],
            preconditions: {
              work_intent_state: "requested",
              dispatcher: issue.evidence["dispatcher"],
              scope_type: issue.evidence["scope_type"],
              scope_id: issue.evidence["scope_id"],
              representative_job_id: issue.evidence["representative_job_id"],
              member_job_ids: issue.evidence["member_job_ids"],
              active_work_unit_ids: []
            }
          )
        end
      end

      class SucceededWorkUnitUnsatisfiedIntent < Base
        def plan
          automatic_plan(
            "satisfy_work_intent_from_succeeded_work_unit",
            primary_work_intent,
            "The WorkUnit succeeded and no active sibling Unit remains for the same Intent, so mark the desired work satisfied.",
            execution_steps: [ "WorkIntent#satisfy!" ],
            preconditions: {
              work_intent_state: %w[requested waiting],
              work_unit_id: issue.evidence["work_unit_id"],
              work_unit_state: "succeeded"
            }
          )
        end
      end

      class SupersededWorkUnitUncancelledIntent < Base
        def plan
          automatic_plan(
            "cancel_work_intent_from_superseded_work_unit",
            primary_work_intent,
            "The WorkUnit was cancelled by newer work and no active sibling Unit remains for the same Intent, so retire the obsolete desired work.",
            execution_steps: [ "WorkIntent#cancel!" ],
            preconditions: {
              work_intent_state: %w[requested waiting],
              work_unit_id: issue.evidence["work_unit_id"],
              work_unit_state: "cancelled",
              preemption_reason: issue.evidence["preemption_reason"]
            }
          )
        end
      end

      class FailedWorkUnitUnfailedIntent < Base
        def plan
          automatic_plan(
            "fail_work_intent_from_failed_work_unit",
            primary_work_intent,
            "The WorkUnit failed and no active sibling Unit remains for the same Intent, so mark the desired work failed instead of leaving it requested.",
            execution_steps: [ "WorkIntent#fail!" ],
            preconditions: {
              work_intent_state: %w[requested waiting],
              work_unit_id: issue.evidence["work_unit_id"],
              work_unit_state: "failed"
            }
          )
        end
      end

      class ResumableAgentSessionPresent < Base
        def plan
          ladder_plan { declared_plan }
        end

        def declared_plan
          return retry_budget_exhausted_plan unless retry_budget_available?

          automatic_plan(
            "resume_failed_step",
            primary_run,
            "A failed agentic Run has a captured session, so resuming is narrower than retrying from scratch.",
            execution_steps: [ "ResumeWorkflowEnqueuer.call" ],
            preconditions: { run_state: "failed", session_available: true, retry_budget_available: true }
          )
        end
      end

      class ResumableAgentSessionMissing < Base
        def plan
          ladder_plan { declared_plan }
        end

        def declared_plan
          return retry_failed_step_without_session if workspace_available? && primary_workflow&.retry_available?
          return retry_workflow_without_session if retry_whole_workflow_safe?

          operator_plan("operator_review_missing_session", "The agent session is missing and no narrower retry path is currently safe.")
        end

        private

        def retry_failed_step_without_session
          return retry_budget_exhausted_plan unless retry_budget_available?

          automatic_plan(
            "retry_failed_step",
            primary_workflow,
            "The session is missing, but the failed workflow workspace is still available.",
            execution_steps: [ "RetryFailedStepEnqueuer.call" ],
            preconditions: { workflow_retry_available: true, workspace_available: true, retry_budget_available: true }
          )
        end

        def retry_workflow_without_session
          return retry_budget_exhausted_plan unless retry_budget_available?

          automatic_plan(
            "retry_workflow",
            primary_workflow,
            "The session and workspace retry path are unavailable, but a fresh workflow retry is safe.",
            execution_steps: [ "RetryWorkflowEnqueuer.call" ],
            preconditions: { retry_workflow_safe: true, retry_budget_available: true }
          )
        end
      end
    end
  end
end
