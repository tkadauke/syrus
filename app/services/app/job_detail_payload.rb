module App
  class JobDetailPayload
    include Rails.application.routes.url_helpers
    WORKFLOWS_PER_PAGE = App::WorkflowNavigation::PER_PAGE
    TIMELINE_PER_PAGE = 50
    TIMELINE_MAX_PER_PAGE = 100

    include WorkflowSerializers
    include DependencySerializers
    include LandingQueue
    include AgentProviderCatalogOptions
    include ProviderRoutingRuleSerialization

    TAB_PAYLOAD_BUILDERS = {
      "summary" => :summary_tab_payload,
      "review" => :review_tab_payload,
      "attachments" => :attachments_tab_payload,
      "source" => :source_tab_payload
    }.freeze

    def self.build(job:, user:, params: {}, client: nil)
      new(job: job, user: user, params: params, client: client).payload
    end

    def self.header(job:, user:, params: {}, client: nil)
      new(job: job, user: user, params: params, client: client).header_payload
    end

    def self.workflows(job:, user:, params: {})
      new(job: job, user: user, params: params).detailed_workflows_payload
    end

    def self.workflow_summaries(job:, user:, params: {})
      new(job: job, user: user, params: params).workflows_payload
    end

    # A cheap freshness token for the workflows payload -- the same
    # fingerprint App::JobWorkflowsSnapshotCache keys its cache on -- so a
    # controller can answer a conditional GET (If-None-Match) with 304
    # without ever building or serializing the response body. See
    # JobsController#workflows.
    def self.workflows_etag(job:, user:, params: {})
      new(job: job, user: user, params: params).workflows_etag
    end

    def self.timeline(job:, page: nil, per: nil)
      new(job: job, user: job.user, params: { page: page, per: per }).timeline_payload
    end

    def self.workflow_preview(workflow:, user:)
      new(job: workflow.job, user: user).workflow_preview_payload(workflow)
    end

    def self.workflow_detail(workflow:, user:)
      new(job: workflow.job, user: user).workflow_detail_payload(workflow)
    end

    def self.build_dependency_options(job:, user:, params: {})
      new(job: job, user: user, params: params).dependency_options_payload
    end

    # Lean re-derivation of just the actions hash, for command endpoints
    # (approve/unapprove/reopen/etc.) that need to hand the frontend a
    # freshly computed set of available buttons in the same response as the
    # state change, instead of waiting on the next full job-detail refetch.
    def self.actions_payload(job:, user:, client: nil)
      new(job: job, user: user, client: client).actions_payload
    end

    def self.tab(job:, user:, tab:)
      new(job: job, user: user).tab_payload(tab)
    end

    def self.provider_routing(job:, user:)
      new(job: job, user: user).provider_routing_payload
    end

    def initialize(job:, user:, params: {}, client: nil)
      @job = job
      @user = user
      @params = params
      @client = client
    end

    def payload
      @workflow_detail = true
      header_payload.merge(
        summary_tab_payload,
        review_tab_payload,
        pending_feedback: pending_feedback_json,
        preview: preview_env_json,
        preview_projects: preview_project_selection.to_a,
        preview_unavailable_reason: preview_project_selection.unavailable_reason,
        deploy: deploy_workflow_json,
        ui_workflow_actions: workflow_action_panels
      )
    end

    def header_payload
      PerformanceLogging.phase("job_detail_payload", job_id: @job.id) do
        result = {
          job: PerformanceLogging.phase("job_detail.job", job_id: @job.id) { job_json },
          repository: PerformanceLogging.phase("job_detail.repository", job_id: @job.id) { repository_json(@job.repository) },
          epic: PerformanceLogging.phase("job_detail.epic", job_id: @job.id) { epic_json(@job.epic) },
          merge_train_status: PerformanceLogging.phase("job_detail.merge_train_status", job_id: @job.id) { App::MergeTrainStatus.for_job(@job, user: @user) },
          origin_chat: PerformanceLogging.phase("job_detail.origin_chat", job_id: @job.id) { origin_chat_json },
          pinned: PerformanceLogging.phase("job_detail.pinned", job_id: @job.id) { @user.job_pins.exists?(job: @job) },
          tags: PerformanceLogging.phase("job_detail.tags", job_id: @job.id) { @job.tags.ordered.map { |tag| tag_json(tag) } },
          tag_options: PerformanceLogging.phase("job_detail.tag_options", job_id: @job.id) { @user.tags.ordered.map { |tag| tag_json(tag) } },
          dependencies: PerformanceLogging.phase("job_detail.dependencies", job_id: @job.id) { job_detail_dependencies.filter_map { |dependency| dependency_json(dependency) } },
          dependents: PerformanceLogging.phase("job_detail.dependents", job_id: @job.id) { job_detail_dependents.filter_map { |dependency| dependent_json(dependency) } },
          unsatisfied_dependencies: PerformanceLogging.phase("job_detail.unsatisfied_dependencies", job_id: @job.id) { unsatisfied_job_detail_dependencies.filter_map { |dependency| dependency_json(dependency) } },
          dependency_target_options: [],
          epic_dependency_target_options: [],
          attachments_count: PerformanceLogging.phase("job_detail.attachments_count", job_id: @job.id) { @job.job_attachments.count },
          pr_links: PerformanceLogging.phase("job_detail.pr_links", job_id: @job.id) { pr_links_json },
          ui_tabs: ::App::UiSlotsPayload.panels_for(slot: "job.detail.tab", context: { job: @job, user: Current.user }),
          landing_queue_entry: PerformanceLogging.phase("job_detail.landing_queue_entry", job_id: @job.id) { landing_queue_entry_json },
          workflows: [],
          active_affecting_workflows: PerformanceLogging.phase("job_detail.active_affecting_workflows", job_id: @job.id) { active_affecting_workflows_json },
          workflows_pagination: PerformanceLogging.phase("job_detail.workflows_pagination", job_id: @job.id) { workflows_pagination_json },
          feature_flags: feature_flags_json,
          actions: PerformanceLogging.phase("job_detail.actions", job_id: @job.id) { actions_json },
          paths: paths_json
        }
        stages = @job.landed_sha.present? ? PerformanceLogging.phase("job_detail.deployment_stages", job_id: @job.id) { deployment_stages_payload } : nil
        result[:deployment_stages] = stages if @job.landed_sha.present? && stages
        result
      end
    end

    def authorization_requests_json
      @job.related_authorization_requests
        .includes(:authorization_items, :origin, :subject, :repository)
        .order(created_at: :desc)
        .map { |request| Permissions::RequestPresenter.new(request, current_user: @user).as_json }
    end

    # The blocked-workflow banner offers the same dismiss action as the
    # workflows list, for the most recent blocked auxiliary workflow.
    def blocked_workflow_dismissal_json
      return nil unless @job.needs_attention? && @job.needs_attention_reason == "agent_cannot_proceed"

      workflow = @job.workflows.where(state: "blocked", trigger_kind: Workflow::TriggerKind::IMPLEMENTED_STATE_COMPATIBLE_VALUES)
        .reorder(created_at: :desc, id: :desc).first
      return nil unless workflow&.operator_dismissable?

      {
        workflow_id: workflow.id,
        slug: workflow.slug,
        reason_text: workflow.blocked_reason_text,
        app_dismiss_path: "/api/v1/app/jobs/#{workflow.job_id}/workflows/#{workflow.id}/dismiss"
      }
    end

    def workflows_payload
      PerformanceLogging.phase("job_workflows_payload", job_id: @job.id, page: workflows_page) do
        {
          workflows: PerformanceLogging.phase("job_workflows.workflows", job_id: @job.id, page: workflows_page) { workflows_json },
          active_affecting_workflows: active_affecting_workflows_json,
          workflows_pagination: workflows_pagination_json,
          ui_workflow_actions: workflow_action_panels
        }
      end
    end

    def detailed_workflows_payload
      @workflow_detail = true
      {
        job_id: @job.id,
        current_intent: work_unit_debug_enabled? ? current_intent_json : nil,
        work_units: work_unit_debug_enabled? ? work_units_json : [],
        active_affecting_workflows: active_affecting_workflows_json,
        workflows: hydrate_queue_wait(workflows_json),
        workflows_pagination: workflows_pagination_json,
        feature_flags: feature_flags_json,
        actions: actions_json,
        paths: paths_json
      }
    end

    def timeline_payload
      PerformanceLogging.phase("job_timeline_payload", job_id: @job.id) do
        events = PerformanceLogging.phase("job_timeline.events.query", job_id: @job.id) { Jobs::Timeline.for(@job) }
        page = [ @params[:page].to_i, 1 ].max
        per = @params[:per].present? ? @params[:per].to_i : TIMELINE_PER_PAGE
        per = per.clamp(1, TIMELINE_MAX_PER_PAGE)
        total = events.size
        # Page from the newest end so the initial request always includes the
        # latest operator-relevant history, while retaining chronological
        # order within each page.
        offset = [ total - (page * per), 0 ].max
        length = [ total - ((page - 1) * per), per ].min
        events = length.positive? ? events.slice(offset, length) : []
        preload_timeline_workflows(events)
        {
          job_id: @job.id,
          events: PerformanceLogging.phase("job_timeline.events.serialize", job_id: @job.id, event_count: events.size) { events.map { |event| timeline_event_json(event) } },
          pagination: { page: page, per: per, total: total, total_pages: (total.to_f / per).ceil }
        }
      end
    end

    def dependency_options_payload
      PerformanceLogging.phase("job_dependency_options_payload", job_id: @job.id) do
        {
          dependency_target_options: PerformanceLogging.phase("job_dependency_options.job_targets", job_id: @job.id) { dependency_target_options },
          epic_dependency_target_options: PerformanceLogging.phase("job_dependency_options.epic_targets", job_id: @job.id) { epic_dependency_target_options }
        }
      end
    end

    def actions_payload
      PerformanceLogging.phase("job_actions_payload", job_id: @job.id) { { actions: actions_json } }
    end

    def tab_payload(tab)
      builder = TAB_PAYLOAD_BUILDERS.fetch(tab.to_s) { raise ArgumentError, "unsupported job tab" }
      public_send(builder)
    end

    def summary_tab_payload
      {
        attachments: attachments_json,
        coverage: latest_coverage_json,
        summary: summary_json,
        test_plan: test_plan_json,
        report: @job.investigation? ? report_json : nil,
        ui_panels: ::App::UiSlotsPayload.panels_for(slot: "job.detail", context: { job: @job, user: Current.user }),
        feedback_history: feedback_history_json,
        classification_attempts: classification_attempts_json,
        authorization_requests: authorization_requests_json,
        current_intent: work_unit_debug_enabled? ? current_intent_json : nil,
        active_work: work_unit_debug_enabled? ? active_work_json : nil,
        work_units: work_unit_debug_enabled? ? work_units_json : []
      }
    end

    def review_tab_payload
      {
        summary: summary_json,
        test_plan: test_plan_json,
        review_artifacts: review_artifacts_json,
        typed_artifacts: typed_artifacts_json,
        review_contributions: ReviewPresentationContributions.frontend_payload,
        visual_evidence: visual_evidence_json,
        coverage: latest_coverage_json
      }
    end

    def review_artifacts_json
      keys = %w[test_plan adversarial_review_iterations security_review_iterations visual_review_iterations]
      workflows = keys.flat_map { |key| artifact_workflows_matching(key) }.uniq(&:id)
      workflows.sort_by { |workflow| [ workflow.created_at || Time.zone.at(0), workflow.id ] }.reverse.flat_map do |workflow|
        test_plan = workflow.artifact("test_plan")
        test_plan_notes = test_plan.is_a?(Hash) && test_plan["notes"].present? ? [ test_plan["notes"] ] : []
        test_plan_notes + review_iteration_summaries(workflow, "adversarial_review_iterations", "Adversarial review") +
          review_iteration_summaries(workflow, "security_review_iterations", "Security review") +
          review_iteration_summaries(workflow, "visual_review_iterations", "Visual review", critique_separator: " - ")
      end.first(6)
    end

    def review_iteration_summaries(workflow, artifact_key, label, critique_separator: nil)
      Array(workflow.artifact(artifact_key)).filter_map do |iteration|
        next unless iteration.is_a?(Hash)
        next unless iteration["iteration"].is_a?(Numeric)
        next unless %w[approved needs_work skipped].include?(iteration["verdict"])
        next if iteration["panel_id"].present? && iteration["aggregate"] != true

        critique = iteration["critique"].to_s
        separator = critique_separator || (critique.present? ? " - " : "")
        "#{label} #{iteration["iteration"]}: #{iteration["verdict"]}#{separator}#{critique}"
      end
    end

    def attachments_tab_payload = { attachments: attachments_json }
    def source_tab_payload = { coverage: latest_coverage_json }

    def provider_routing_payload
      {
        job_provider_setting_options: job_provider_setting_options,
        provider_routing_options: provider_routing_options_json(@user),
        provider_routing_rules: provider_routing_rules_json(scope_type: "job", scope_id: @job.id),
        inherited_provider_routing_context: provider_routing_inherited_context_json(
          scope_type: "job", scope_id: @job.id, job_id: @job.id,
          repository_id: @job.repository_id, user_id: @job.effective_owner_id
        ),
        provider_routing_resolution: provider_routing_resolution_json,
        active_provider_routing_holds: active_provider_routing_holds_json
      }
    end

    def pending_feedback_json
      scope = @job.pr_review_comments.order(:comment_created_at, :id)
      scope = if @job.repository.feedback_policy_confirm?
        scope.pending_for_operator_review
      else
        scope.retryable_handling_review
      end

      scope.map do |comment|
        {
          id: comment.id,
          github_handle: comment.github_handle,
          attributed_to: comment.attributed_to,
          pr_type: comment.pr_type,
          comment_kind: comment.comment_kind,
          body: comment.body,
          comment_created_at: iso8601(comment.comment_created_at),
          handling_state: comment.handling_state || "pending",
          handling_workflow_id: comment.handling_workflow_id,
          handling_failed_at: iso8601(comment.handling_failed_at),
          handling_failure_reason: comment.handling_failure_reason,
          classification: comment.classification_audit,
          retryable: comment.retryable_handling_without_workflow_load?
        }
      end
    end

    # Discovery can be interrupted at any point. Read ownership without
    # triggering terminal workflow reconciliation from active_runtime_workflows.
    def coding_mode_takeover_available?
      coding_mode_takeover_blocked_reason(writable: JobPolicy.new(@user, @job).manage_execution?, read_only: true).nil?
    end

    private

    def attachments_json
      @job.job_attachments.includes(file_attachment: :blob).map { |attachment| attachment_json(attachment) }
    end

    def feature_flags_json
      {
        coding_mode: Feature.coding_mode_enabled?,
        local_mode: Feature.local_mode_enabled?,
        work_unit_debug: work_unit_debug_enabled?
      }
    end

    def work_unit_debug_enabled?
      @work_unit_debug_enabled = AppSetting.show_work_unit_debug? unless defined?(@work_unit_debug_enabled)
      @work_unit_debug_enabled
    end

    def job_provider_setting_options
      PerformanceLogging.phase("job_detail.job.provider_setting_options", job_id: @job.id) do
        provider_options = agent_provider_catalog_options(@user).fetch(:agent_providers)
        Job.provider_settings.map do |setting|
          provider_option = provider_options.find { |option| option[:value] == setting }
          {
            value: setting,
            label: setting == "default" ? "Default" : App::Presentation.agent_provider_label(setting),
            configured: setting == "default" || PerformanceLogging.phase("job_detail.job.agent_provider_configured", job_id: @job.id, provider: setting) { @user.agent_provider_configured?(setting) },
            models: provider_option ? provider_option[:models] : []
          }
        end
      end
    end

    def job_json
      question_policy = AgentQuestions::PolicyResolution.for(@job)
      job_detail_dependencies
      workflow_agent_provider = PerformanceLogging.phase("job_detail.job.workflow_agent_provider", job_id: @job.id) { @job.workflow_agent_provider }
      provider_availability = PerformanceLogging.phase("job_detail.job.provider_availability", job_id: @job.id, provider: workflow_agent_provider) do
        App::ProviderAvailability.for_user(@user, workflow_agent_provider)
      end
      any_active_run = job_has_active_runtime_work?
      latest_run_for_retry_state = PerformanceLogging.phase("job_detail.job.latest_run_for_retry_state", job_id: @job.id) { latest_run_for_retry_state }
      retry_state = PerformanceLogging.phase("job_detail.job.retry_state", job_id: @job.id) do
        ::App::RetryState.for(@job, latest_run: latest_run_for_retry_state, any_active_run: any_active_run)
      end
      job_approvals = PerformanceLogging.phase("job_detail.job.approvals", job_id: @job.id) { job_approvals_with_users }
      approval_status = PerformanceLogging.phase("job_detail.job.approval_status", job_id: @job.id) { approval_status_json(job_approvals) }
      active_repair_work = PerformanceLogging.phase("job_detail.job.active_repair_work", job_id: @job.id) { active_repair_work_for_job }
      source_chat = PerformanceLogging.phase("job_detail.job.source_chat", job_id: @job.id) { source_chat_payload }
      workflows_count = PerformanceLogging.phase("job_detail.job.workflows_count", job_id: @job.id) { workflow_total_count }
      runs_count = PerformanceLogging.phase("job_detail.job.runs_count", job_id: @job.id) { job_runs_count }
      cost_snapshot = PerformanceLogging.phase("job_detail.job.cost_snapshot", job_id: @job.id) { job_cost_snapshot }
      prepare_skip_reason = PerformanceLogging.phase("job_detail.job.prepare_skip_reason", job_id: @job.id) { payload_prepare_skip_reason }
      start_blocked = PerformanceLogging.phase("job_detail.job.start_blocked", job_id: @job.id) do
        {
          reason: job_start_blocked_reason,
          at: job_start_blocked_at,
          next_check_at: job_start_blocked_next_check_at,
          count: job_start_blocked_count,
          details: job_start_blocked_details,
          breakdown: job_start_blocked_breakdown
        }
      end

      latest_workflow = @job.latest_workflow
      display_state = summary_state(@job)
      landing_work = active_work_units_for_job.any? { |unit| WorkDefinitions.landing_lock_kinds.include?(unit.kind) }
      {
        id: @job.id,
        entity_revision: @job.entity_revision,
        slug: @job.slug,
        kind: @job.kind,
        investigation: @job.investigation?,
        state: @job.state,
        summary_state: display_state,
        work_status: App::WorkStatus.job(@job, workflow: latest_workflow, blocked_reason: start_blocked[:reason],
                                         repairing: active_repair_work.present?, landing: landing_work,
                                         running: display_state == "running", paused: display_state == "paused"),
        priority: @job.priority,
        validity: @job.validity,
        triaging_reason: @job.triaging_reason,
        triaging_uncertainty_reason: @job.triaging_uncertainty_reason,
        credential_mode: @job.credential_mode,
        agent_provider: workflow_agent_provider,
        agent_provider_label: App::Presentation.agent_provider_label(workflow_agent_provider),
        job_provider_setting: @job.job_provider_setting,
        model: @job.model,
        effort_level: @job.effort_level,
        planned_execution: @job.planned_execution_json,
        planned_execution_override: planned_execution_override_json,
        placement_recommendation: placement_recommendation_json,
        provider_availability: provider_availability,
        provider_failover: App::ProviderFailoverPayload.for_workflow(latest_workflow, configured_provider: workflow_agent_provider),
        stack_base: @job.stack_base,
        parent_job_id: @job.parent_job_id,
        effective_base_branch: @job.effective_base_branch,
        issue_number: @job.issue_number,
        issue_url: issue_url,
        issue_title: @job.issue_title,
        title: @job.issue_title,
        title_pending: @job.title_pending?,
        repository_slug: @job.repository.slug,
        issue_body: @job.issue_body,
        branch_name: @job.branch_name,
        pr_number: @job.pr_number,
        pr_url: pr_url(@job.pr_number),
        external_pr_number: @job.external_pr_number,
        external_pr_url: pr_url(@job.external_pr_number),
        no_pr_reason: no_pr_reason_json,
        pr_mergeable: @job.pr_mergeable,
        pr_mergeable_checked_at: iso8601(@job.pr_mergeable_checked_at),
        pr_checks: pr_checks_json,
        commits_behind_base: @job.commits_behind_base,
        last_seen_comment_at: iso8601(@job.last_seen_comment_at),
        last_feedback_addressed_at: iso8601(@job.last_feedback_addressed_at),
        last_ci_handled_sha: @job.last_ci_handled_sha,
        closure_reason: @job.closure_reason,
        closure_provenance: closure_provenance_json,
        rollback_of: rollback_reference_json(@job.rollback_of),
        unlanded_by: rollback_reference_json(unland_audit[:successful]),
        unland: unland_json(@job),
        emergency_landed_at: iso8601(@job.emergency_landed_at),
        emergency_landed_by_user: user_reference_json(@job.emergency_landed_by_user),
        emergency_landed_by_membership_tier: @job.emergency_landed_by_membership_tier,
        emergency_land_source_sha: @job.emergency_land_source_sha,
        emergency_land_skipped_controls: @job.emergency_land_skipped_controls,
        runaway_protection: @job.runaway_protection,
        failure_count: @job.failure_count,
        landing_failure_reason: @job.landing_failure_reason,
        retry_state: retry_state,
        approved_at: iso8601(@job.approved_at),
        approved_via: @job.approved_via,
        approved_by_user_id: @job.approved_by_user_id,
        creator_user: user_reference_json(@job.user),
        created_by_current_user: @job.user_id == @user.id,
        owner_user_id: @job.owner_user_id,
        owner_user: owner_user_json(@job.owner_user),
        approval_evidence: approval_evidence_json,
        job_approvals: job_approvals.map { |a| job_approval_json(a) },
        approval_status: approval_status,
        claimed_at: iso8601(@job.claimed_at),
        claimed_by_user: owner_json(@job.claimed_by_user),
        claimed_by_current_user: @job.claimed_by_user_id == @user.id,
        invalidation_reason: @job.invalidation_reason,
        invalidation_evidence: @job.invalidation_evidence,
        landing_blocker_override_requested_at: iso8601(@job.landing_blocker_override_requested_at),
        landing_blocker_override_requested_by: user_reference_json(@job.landing_blocker_override_requested_by_user),
        origin: origin_json,
        goal_provenance: App::GoalProvenancePayload.for(@job),
        proposer: App::ProposerPayload.for(@job),
        epic_id: @job.epic_id,
        total_cost_usd: cost_snapshot.fetch(:total_cost_usd)&.to_f,
        billed_runs_count: cost_snapshot.fetch(:billed_runs_count),
        source_chat: source_chat,
        discussion_chat: discussion_chat_json,
        workflows_count: workflows_count,
        runs_count: runs_count,
        any_active_run: any_active_run,
        prepare_skipped: prepare_skip_reason.present?,
        prepare_skip_reason: prepare_skip_reason,
        active_repair_work: active_repair_work_json(active_repair_work),
        created_at: iso8601(@job.created_at),
        updated_at: iso8601(@job.updated_at),
        started_at: iso8601(@job.started_at),
        finished_at: iso8601(@job.finished_at),
        delivery_status: DeliveryStatus.for(job: @job, policy: delivery_policy),
        delivery_track: delivery_policy.job_delivery_track(@job),
        delivery_target_ref: delivery_policy.job_landing_branch(@job),
        needs_attention: @job.needs_attention?,
        needs_attention_reason: @job.needs_attention_reason,
        pending_chat_feedback: @job.job_chat_feedbacks.pending.oldest_first.map { |feedback|
          { id: feedback.id, feedback: feedback.feedback, workflow_id: feedback.workflow_id, created_at: iso8601(feedback.created_at) }
        },
        has_open_agent_question: AgentQuestion.active.joins(:run).where(runs: { job_id: @job.id }).exists?,
        question_eagerness: question_policy.eagerness,
        question_eagerness_source: question_policy.eagerness_source,
        blocked_workflow_dismissal: blocked_workflow_dismissal_json,
        needs_attention_since: iso8601(@job.needs_attention_since),
        grace_period_expires_at: iso8601(@job.grace_period_expires_at),
        main_branch_repair: @job.main_branch_repair?,
        start_blocked_reason: start_blocked.fetch(:reason),
        start_blocked_at: start_blocked.fetch(:at),
        start_blocked_next_check_at: start_blocked.fetch(:next_check_at),
        start_blocked_count: start_blocked.fetch(:count),
        start_blocked_details: start_blocked.fetch(:details),
        start_blocked_breakdown: start_blocked.fetch(:breakdown)
      }.merge(deployment_stages_json).merge(review_gate_fields_json)
    end

    def closure_provenance_json
      transition = StateTransition.for_subject(@job).where(to_state: "closed").recent.first
      return if transition.nil?

      metadata = transition.metadata.to_h
      {
        actor_type: metadata["actor_type"] || (transition.user_id ? "human" : "system"),
        actor_id: metadata["actor_id"] || transition.user_id,
        via: metadata["via"] || transition.source,
        references: metadata["closure_references"] || [],
        note: metadata["closure_note"]
      }
    end

    def rollback_reference_json(job)
      return nil unless job

      {
        id: job.id, slug: job.slug, title: job.issue_title, state: job.state,
        closure_reason: job.closure_reason, path: job_path(job),
        pr_number: job.pr_number, pr_url: job.pr_number && "https://github.com/#{job.repository.slug}/pull/#{job.pr_number}"
      }
    end

    def active_provider_routing_holds_json
      ProviderRoutingHold.active
        .joins(:workflow)
        .where(workflows: { job_id: @job.id })
        .order(:created_at)
        .map do |hold|
          {
            id: hold.id,
            workflow_id: hold.workflow_id,
            provider_routing_rule_id: hold.provider_routing_rule_id,
            reason: hold.reason,
            resumption_mode: hold.resumption_mode,
            next_reevaluation_at: hold.next_reevaluation_at&.iso8601,
            created_at: hold.created_at.iso8601
          }
        end
    end

    # Fields contributed by plugin-owned review gates (e.g. effective review
    # configuration). A deployment without the owning plugin contributes none.
    def review_gate_fields_json
      Syrus::Plugin::ReviewContributions.contributions(:review_gates).each_with_object({}) do |provider, fields|
        next unless provider.respond_to?(:job_detail_fields)

        result = Syrus::PluginInvocation.call(
          extension_point: :review_gate, provider:, operation: :job_detail_fields, on_decline: {}
        ) { provider.job_detail_fields(@job) }
        fields.merge!(Syrus::PluginInvocation.value(result))
      end
    end

    def provider_routing_resolution_json
      workflow = @job.latest_workflow
      task_key = workflow&.trigger_kind.presence || "initial"
      workflow_trigger_kind = workflow&.trigger_kind.presence || task_key

      ProviderRouting::Resolver
        .resolve(job: @job, task_key: task_key, workflow_trigger_kind: workflow_trigger_kind)
        .explanation
    end

    def latest_run_for_retry_state
      @job.runs
          .reorder(created_at: :desc, id: :desc)
          .select(:id, :job_id, :step_id, :state, :created_at, :finished_at, :updated_at)
          .includes(:run_diagnostic)
          .first
    end

    def workflow_total_count
      @workflow_total_count ||= @job.workflows.count
    end

    def job_runs_count
      job_run_snapshot.fetch(:runs_count)
    end

    def job_cost_snapshot
      snapshot = job_run_snapshot
      billed_runs_count = snapshot.fetch(:billed_runs_count)

      {
        billed_runs_count: billed_runs_count,
        total_cost_usd: billed_runs_count.zero? ? nil : snapshot.fetch(:total_cost_usd)
      }
    end

    def classification_attempts_json
      @job.classification_attempts
          .includes(:spawned_process)
          .latest_first
          .limit(10)
          .map { |attempt| classification_attempt_json(attempt) }
    end

    def classification_attempt_json(attempt)
      process = attempt.spawned_process
      {
        id: attempt.id,
        started_at: iso8601(attempt.started_at),
        finished_at: iso8601(attempt.finished_at),
        duration_seconds: attempt.finished_at && attempt.started_at ? (attempt.finished_at - attempt.started_at).round(1) : nil,
        in_flight: attempt.in_flight?,
        outcome: attempt.outcome,
        decision: attempt.decision,
        error: attempt.error,
        raw_output: attempt.raw_output,
        agent_provider: attempt.agent_provider,
        spawned_process_id: attempt.spawned_process_id,
        spawned_process_path: process ? "/admin/processes/#{process.id}" : nil,
        spawned_process_outcome: process&.outcome
      }
    end

    def job_run_snapshot
      @job_run_snapshot ||= begin
        runs_count, billed_runs_count, total = Run.unscoped
          .where(job_id: @job.id)
          .pick(
            Arel.sql("COUNT(*)"),
            Arel.sql("COUNT(cost_usd)"),
            Arel.sql("COALESCE(SUM(cost_usd), 0)")
          )

        {
          runs_count: runs_count.to_i,
          billed_runs_count: billed_runs_count.to_i,
          total_cost_usd: total.to_d
        }
      end
    end

    def payload_prepare_skip_reason
      return "repository_configuration" unless @job.repository.effective_prepare_enabled
      return "issue_label" if @job.prepare_skip_reason_override == "issue_label"
      return "issue_label" if @job.skip_prepare?
      return "issue_label" if artifact_workflows_matching("prepare_skipped_reason").any? { |workflow| workflow.artifact("prepare_skipped_reason") == "issue_label" }

      nil
    end

    def job_detail_dependencies
      @job_detail_dependencies ||= begin
        records = @job
          .dependencies
          .includes(:created_by_user, depends_on_job: [ :epic, :repository ], depends_on_epic: :repository)
          .to_a
        @job.association(:dependencies).target = records
        @job.association(:dependencies).loaded!
        records
      end
    end

    def unsatisfied_job_detail_dependencies
      return @unsatisfied_job_detail_dependencies if defined?(@unsatisfied_job_detail_dependencies)

      job_detail_dependencies
      @unsatisfied_job_detail_dependencies = @job.unsatisfied_dependencies
    end

    def job_has_active_runtime_work?
      return @job_has_active_runtime_work if defined?(@job_has_active_runtime_work)

      @job_has_active_runtime_work = PerformanceLogging.phase("job_detail.job.active_runtime_work", job_id: @job.id) do
        job_has_active_run? || active_work_units_for_job.any?
      end
    end

    def job_has_active_run?
      return @job_has_active_run if defined?(@job_has_active_run)

      @job_has_active_run = job_active_run_states.any?
    end

    def job_active_run_states
      cache_ivar = :@job_active_run_states
      return instance_variable_get(cache_ivar) if instance_variable_defined?(cache_ivar)

      scope = @job.runs.where(state: Run::ACTIVE_STATES)
      instance_variable_set(cache_ivar, scope.reorder(nil).distinct.pluck(:state))
    end

    def active_work_units_for_job
      return @active_work_units_for_job if defined?(@active_work_units_for_job)

      @active_work_units_for_job = PerformanceLogging.phase("job_detail.job.active_work_units", job_id: @job.id) do
        if work_unit_debug_enabled?
          work_unit_members_for_job.map(&:work_unit).uniq
        else
          WorkUnits::Ownership.active_units_for_job(@job)
        end
      end
    end

    def active_repair_work_for_job
      return @active_repair_work_for_job if defined?(@active_repair_work_for_job)

      unit = active_work_units_for_job.find { |candidate| WorkDefinitions.active_repair_work_kinds.include?(candidate.kind) }
      @active_repair_work_for_job = unit && WorkUnits::Ownership::ActiveWork.new(kind: unit.kind, workflow: unit.workflow, work_unit: unit)
    end

    def active_repair_work_json(active_work)
      return nil unless active_work

      workflow = active_work.workflow
      unit = active_work.work_unit
      {
        kind: active_work.kind,
        workflow_id: workflow&.id,
        workflow_state: workflow&.state,
        work_unit_id: unit&.id,
        work_unit_state: unit&.state,
        blocked_reason: unit&.blocked_reason
      }
    end

    def repository_json(repository)
      {
        id: repository.id,
        slug: repository.slug,
        owner: repository.owner,
        name: repository.name,
        default_branch: repository.default_branch,
        auto_merge_enabled: repository.auto_merge_enabled,
        approval_propagates_to_github: repository.approval_propagates_to_github,
        review_policy: repository.review_policy,
        feedback_policy: repository.feedback_policy,
        credential_mode: repository.credential_mode,
        main_health: repository.main_health,
        landing_paused: repository.landing_paused?,
        main_branch_repair_blocks_work: repository.main_branch_repair_blocks_work?,
        repository_path: repository_path(repository),
        edit_repository_path: edit_repository_path(repository)
      }
    end

    def deployment_stages_json
      return {} if @job.landed_sha.blank?

      stages = deployment_stages_payload
      return {} unless stages

      { deployment_stages: stages }
    end

    def deployment_stages_payload
      @deployment_stages_payload ||= App::DeploymentStagesPayload.for_job(@job)
    end

    def epic_json(epic)
      return unless epic

      {
        id: epic.id,
        number: epic.number,
        display_number: epic.slug,
        title: epic.title,
        state: epic.state,
        epic_path: epic_path(epic)
      }
    end

    # Where the Job came from, resolved through whichever plugin owns the
    # origin. Core used to render a ScheduledTask here by name; now it does not
    # know what kind of thing it is linking to, and an origin whose plugin is
    # gone degrades to the raw identifier with no link.
    def origin_json
      return nil if @job.origin_id.blank?

      {
        key: @job.origin,
        id: @job.origin_id,
        label: Job::Origin.label(@job),
        url: Job::Origin.url(@job)
      }
    end

    def tag_json(tag)
      {
        id: tag.id,
        name: tag.name,
        color: tag.color
      }
    end

    def owner_user_json(owner_user)
      return nil unless owner_user

      {
        id: owner_user.id,
        email_address: owner_user.email_address
      }
    end

    def user_reference_json(user)
      return nil unless user

      {
        id: user.id,
        display_name: user.display_name,
        email_address: user.email_address
      }
    end

    # Auto-approval audit trail — nil unless the Job was auto-approved via
    # AutoApprovalRule or MainBranchRepairAutoApprover. Enriches the raw
    # evidence hash with a link back to the Workflow that produced the
    # approving grader run.
    def approval_evidence_json
      evidence = @job.approval_evidence
      return nil if evidence.blank?

      grader_step_id = evidence["grader_step_id"]
      grader_step = grader_step_id.present? ? Step.find_by(id: grader_step_id) : nil

      {
        rule: evidence["rule"],
        source: evidence["source"],
        grader_step_id: grader_step_id,
        grader_step_workflow_path: grader_step ? "#{job_path(@job)}?tab=workflows#workflow-#{grader_step.workflow_id}" : nil
      }
    end

    def job_approval_json(approval)
      {
        id: approval.id,
        user_id: approval.user_id,
        user_email: approval.user.email_address,
        approved_at: iso8601(approval.approved_at)
      }
    end

    def job_approvals_with_users
      @job.job_approvals.includes(:user).to_a
    end

    def approval_status_json(approvals = job_approvals_with_users)
      policy_name = @job.repository.review_policy
      policy_obj = ReviewPolicies.for(policy_name).new(@job, approvals: approvals)

      {
        policy: policy_name,
        satisfied: policy_obj.satisfied?,
        pending_description: policy_obj.pending_description,
        approvals_count: approvals.size
      }
    end

    def no_pr_reason_json
      artifact_workflows_matching("no_pr_reason", order: { created_at: :desc, id: :desc }).each do |workflow|
        reason = workflow.artifact("no_pr_reason")
        return reason if reason.is_a?(Hash)
      end

      nil
    end

    def attachment_json(attachment)
      {
        id: attachment.id,
        kind: attachment.kind,
        attachment_type: attachment.attachment_type,
        title: attachment.title,
        filename: attachment.filename,
        content_type: attachment.content_type,
        byte_size: attachment.byte_size,
        uploaded_file: attachment.uploaded_file?,
        file_path: attachment.file.attached? ? "/api/v1/app/jobs/#{@job.id}/attachments/#{attachment.id}/file" : nil,
        content_path: attachment.file.attached? ? "/api/v1/app/jobs/#{@job.id}/attachments/#{attachment.id}/content" : nil,
        created_at: iso8601(attachment.created_at),
        app_delete_path: "/api/v1/app/jobs/#{@job.id}/attachments/#{attachment.id}"
      }
    end

    def delivery_policy
      @delivery_policy ||= DeliveryPolicy.for(repository: @job.repository, job: @job)
    end

    def pr_links_json
      @job.pr_links.includes(:source_repository, :target_repository).order(:role).map { |link| pr_link_json(link) }
    end

    def pr_link_json(link)
      {
        id: link.id,
        role: link.role,
        source_repository_slug: link.source_repository&.slug,
        source_ref: link.source_ref,
        target_repository_slug: link.target_repository&.slug,
        target_ref: link.target_ref,
        pr_number: link.pr_number,
        pr_url: pr_link_url(link),
        pr_state: link.metadata.to_h["pr_state"],
        created_at: iso8601(link.created_at),
        updated_at: iso8601(link.updated_at)
      }
    end

    def pr_link_url(link)
      return nil if link.pr_number.blank? || link.target_repository.blank?

      "https://github.com/#{link.target_repository.owner}/#{link.target_repository.name}/pull/#{link.pr_number}"
    end

    # `send_job_upstream` is the only job-scoped ref-movement action
    # (`submit_branch_upstream` operates on a repository's track branch, not
    # a single Job, and is surfaced on the repository Delivery section
    # instead — see App::DeliveryTracksPayload). Returns nil when the
    # repository hasn't configured `delivery.ref_movement_actions.send_job_upstream`
    # at all, matching RefMovementActionsSummary's own omission behavior.
    def send_job_upstream_action_json
      RefMovementActionsSummary.for(repository: @job.repository, job: @job).find { |action| action[:name] == "send_job_upstream" }
    end

    # Collects typed artifacts from every artifact-bearing workflow. Earlier
    # versions of this method deduplicated by `type`, keeping only the most
    # recent workflow's entry — which silently dropped older visual/adversarial
    # review rounds. Every entry is now preserved, tagged with provenance
    # (workflow/run/step, trigger_kind, base_sha/head_sha, and, when known,
    # diff_review_version_id) so the review UI can group and filter rounds
    # instead of collapsing them.
    def typed_artifacts_json
      renderer_map = Syrus::Plugin::Surface
        .contributions(:artifact_renderers)
        .each_with_object({}) { |klass, hash| hash[klass.artifact_type] = klass.renderer_type.to_s }

      artifact_workflows_matching("typed_artifacts").flat_map do |wf|
        next [] unless wf.artifacts.is_a?(Hash)

        Array(wf.artifact("typed_artifacts")).filter_map do |entry|
          next unless entry.is_a?(Hash) && entry["type"].present?

          typed_artifact_json(entry, wf, renderer_map)
        end
      end
    end

    def visual_evidence_json
      evidence = WorkflowVisualEvidence.joins(:workflow)
        .merge(@job.workflows)
        .includes(image_attachment: :blob)
        .order(:captured_at, :id)

      {
        captured_count: evidence.size,
        submitted_count: evidence.count(&:submitted?),
        screenshots: evidence.map do |item|
          {
            id: item.stable_id,
            workflow_id: item.workflow_id,
            run_id: item.run_id,
            sequence: item.sequence,
            status: item.status,
            captured_at: item.captured_at&.iso8601(3),
            page: item.page_identity,
            viewport: item.viewport,
            device: item.device,
            submission_failed: item.submission_failed_at.present?,
            image_url: "/api/v1/app/jobs/#{@job.id}/visual_evidence/#{item.stable_id}",
            original_url: "/api/v1/app/jobs/#{@job.id}/visual_evidence/#{item.stable_id}",
            thumbnail_url: "/api/v1/app/jobs/#{@job.id}/visual_evidence/#{item.stable_id}/thumbnail"
          }
        end
      }
    end

    def typed_artifact_json(entry, workflow, renderer_map)
      {
        type: entry["type"],
        title: entry["title"],
        payload: entry["payload"],
        created_at: entry["created_at"],
        renderer_type: entry["renderer_type"].presence || renderer_map[entry["type"]] || renderer_map[entry["original_type"]],
        workflow_id: entry["workflow_id"] || workflow.id,
        run_id: entry["run_id"],
        step_id: entry["step_id"],
        trigger_kind: entry["trigger_kind"].presence || workflow.trigger_kind,
        base_sha: entry["base_sha"],
        head_sha: entry["head_sha"],
        diff_review_version_id: entry["diff_review_version_id"]
      }
    end

    def latest_coverage_json
      entry = artifact_workflows_matching("coverage").filter_map do |workflow|
        next unless workflow.artifacts.is_a?(Hash)

        coverage = workflow.artifact("coverage")
        next unless coverage.is_a?(Hash)

        [ workflow, coverage ]
      end.max_by { |workflow, _coverage| [ workflow.created_at || Time.zone.at(0), workflow.id ] }
      return unless entry

      workflow, coverage = entry
      {
        workflow_id: workflow.id,
        coverage: coverage_artifact_json(coverage)
      }
    end

    def summary_json
      if (entry = latest_canonical_metadata_entry)
        workflow, metadata = entry
        return {
          workflow_id: workflow.id,
          text: metadata["summary"],
          finished_at: iso8601(workflow.finished_at)
        }
      end

      run = @job.runs
                .where.not(agent_summary: [ nil, "" ])
                .select(:id, :job_id, :agent_summary, :finished_at, :created_at)
                .reorder(created_at: :desc, id: :desc)
                .first
      return unless run

      {
        run_id: run.id,
        text: run.agent_summary,
        finished_at: iso8601(run.finished_at)
      }
    end

    # The investigation Job deliverable: a narrative report submitted via the
    # submit_report MCP tool, with no PR to fall back on. Only ever present on
    # `Job#investigation?` Jobs (Workflows::Investigation's submit_report step
    # is the only writer of the "investigation_report" artifact key).
    def report_json
      artifact_workflows_matching("investigation_report", order: { created_at: :desc, id: :desc }).each do |workflow|
        report = workflow.artifact("investigation_report")
        next unless report.is_a?(Hash)

        return {
          workflow_id: workflow.id,
          title: report["title"],
          narrative: report["narrative"],
          findings: Array(report["findings"]),
          escalate: report["escalate"] == true,
          escalation_reason: report["escalation_reason"].presence,
          references: report_references_json(report["references"])
        }
      end

      nil
    end

    # Resolves each reference (an artifact `type` plus an optional caption)
    # against the same typed_artifacts the Artifacts tab already renders, so
    # the Report view can inline screenshots/artifacts by reusing
    # ArtifactBody instead of duplicating their payloads.
    def report_references_json(references)
      artifacts_by_type = typed_artifacts_json.index_by { |artifact| artifact[:type] }

      Array(references).filter_map do |reference|
        next unless reference.is_a?(Hash)

        type = reference["type"]
        next if type.blank?

        {
          type: type,
          caption: reference["caption"].presence,
          artifact: artifacts_by_type[type]
        }
      end
    end

    def test_plan_json
      entry = test_plan_workflows.filter_map do |workflow|
        next unless workflow.artifacts.is_a?(Hash)

        plan = canonical_test_plan_for(workflow)
        next unless plan.is_a?(Hash) && plan.present?

        steps = Array(plan["steps"]).map(&:to_s).map(&:strip).reject(&:empty?)
        next if steps.empty?

        [ workflow, plan, steps ]
      end.max_by { |workflow, _plan, _steps| workflow.created_at }
      return unless entry

      workflow, plan, steps = entry

      {
        workflow_id: workflow.id,
        steps: steps,
        notes: plan["notes"].presence
      }
    end

    def test_plan_workflows
      workflows = artifact_workflows_matching(
        "test_plan",
        states: "succeeded",
        trigger_kinds: %w[initial retry]
      ) + artifact_workflows_matching("job_metadata", states: "succeeded")
      workflows.uniq(&:id)
    end

    def latest_canonical_metadata_entry
      artifact_workflows_matching("job_metadata", states: "succeeded").filter_map do |workflow|
        next unless workflow.succeeded?

        metadata = workflow.artifact("job_metadata")
        next unless metadata.is_a?(Hash)
        next unless metadata["changed"] == true
        next if metadata["summary"].blank?

        [ workflow, metadata ]
      end.max_by { |workflow, _metadata| [ workflow.finished_at || workflow.created_at, workflow.id ] }
    end

    def canonical_test_plan_for(workflow)
      metadata = workflow.artifact("job_metadata")
      if metadata.is_a?(Hash) && metadata["changed"] == true && metadata["test_plan"].is_a?(Hash)
        return metadata["test_plan"]
      end

      return workflow.artifact("test_plan") if %w[initial retry].include?(workflow.trigger_kind)

      nil
    end


    def origin_chat_json
      source_chat = source_chat_payload
      message_id = source_chat&.dig(:message_id)
      return unless message_id

      {
        chat_session_id: source_chat.fetch(:chat_id),
        message_id: message_id
      }
    end

    # anchor: false -- the header renders this alongside origin_chat's
    # message-anchored "View in chat" deeplink, so this link stays a plain,
    # generic pointer to the chat instead of duplicating that same target.
    def source_chat_payload
      @source_chat_payload ||= App::JobSourceChat.for(@job, anchor: false)
    end

    # The "Chat about this" link (see JobChatsController), distinct from
    # source_chat_payload's proposal-provenance chat. Present once a chat has
    # been attached, whether or not the Job was itself proposed from a chat --
    # except when it's the very same chat as source_chat_payload:
    # ChatProposalFiler auto-attaches the proposing chat session to the Job it
    # files, so confirming a proposal makes discussion_chat and source_chat
    # resolve to the identical ChatSession. Rendering both then showed the
    # same chat linked twice under different labels (a duplicate-link bug
    # report: "Redundant links to chat").
    def discussion_chat_json
      chat = discussion_chat
      return nil unless chat
      return nil if source_chat_payload&.fetch(:chat_id) == chat.id

      {
        chat_id: chat.id,
        chat_title: chat.title.presence,
        path: chat_path(chat)
      }
    end

    def discussion_chat
      return @discussion_chat if defined?(@discussion_chat)

      @discussion_chat = @job.discussion_chat
    end

    def feedback_history_json
      feedback_history_workflows
        .filter_map do |workflow|
          feedback_entry_for(workflow)
        end
    end

    def feedback_history_workflows
      workflows = artifact_workflows_matching(
        "chat_feedback",
        trigger_kinds: [ "chat_feedback" ]
      ) + artifact_workflows_matching(
        "pr_comments",
        trigger_kinds: [ "pr_comment" ]
      )
      workflows.uniq(&:id).sort_by { |workflow| [ workflow.created_at || Time.zone.at(0), workflow.id ] }
    end

    def feedback_entry_for(workflow)
      feedback_kind = Workflow::FeedbackKind.for(workflow)
      return unless feedback_kind&.present?

      feedback_history_entry_json(
        workflow,
        kind: feedback_kind.kind_name,
        body: feedback_kind.history_body,
        feedback_source: feedback_kind.feedback_source
      )
    end

    def feedback_history_entry_json(workflow, kind:, body:, feedback_source:)
      {
        kind: kind,
        body: body,
        created_at: iso8601(workflow.created_at),
        state: workflow.state,
        feedback_source: feedback_source,
        workflow_id: workflow.id,
        workflow_slug: workflow.slug,
        workflow_path: "#{job_path(@job)}?tab=workflows#workflow-#{workflow.id}"
      }
    end

    def artifact_workflows_matching(*keys, order: { created_at: :asc, id: :asc }, states: nil, trigger_kinds: nil)
      workflows = artifact_workflows_cache.select { |workflow| artifact_workflow_matches_keys?(workflow, keys) }
      workflows = workflows.select { |workflow| Array(states).map(&:to_s).include?(workflow.state) } if states.present?
      workflows = workflows.select { |workflow| Array(trigger_kinds).map(&:to_s).include?(workflow.trigger_kind) } if trigger_kinds.present?
      sort_artifact_workflows(workflows, order)
    end

    def artifact_workflows_cache
      @artifact_workflows_cache ||= artifact_workflows_scope.to_a
    end

    def artifact_workflows_scope
      @job.workflows
        .select(:id, :job_id, :trigger_kind, :state, :created_at, :finished_at)
        .where(<<~SQL.squish)
          EXISTS (
            SELECT 1 FROM workflow_artifact_values
            WHERE workflow_artifact_values.workflow_id = workflows.id
          )
        SQL
        .preload(:workflow_artifact_values)
        .reorder(created_at: :asc, id: :asc)
    end

    def sort_artifact_workflows(workflows, order)
      workflows.sort do |left, right|
        result = 0
        order.each do |attribute, direction|
          comparison = compare_artifact_workflow_values(left.public_send(attribute), right.public_send(attribute))
          comparison = -comparison if direction.to_s == "desc"
          unless comparison.zero?
            result = comparison
            break
          end
        end
        result
      end
    end

    def compare_artifact_workflow_values(left, right)
      left ||= 0
      right ||= 0
      left = left.to_i if left.respond_to?(:to_i)
      right = right.to_i if right.respond_to?(:to_i)
      left <=> right
    end

    def artifact_workflow_matches_keys?(workflow, keys)
      return true if keys.empty?

      artifacts = workflow.artifacts
      return false unless artifacts.is_a?(Hash)

      keys.all? { |key| artifacts.key?(key.to_s) }
    end

    # Reset Job keeps this Job and restarts it on the current base, unlike
    # restart (Start over), which closes it and creates a new Job. Only
    # surfaced for failed Jobs the reset service considers eligible.
    def reset_job_action(writable)
      return nil unless writable && @job.failed?
      return nil if ResetJobs::Operation.preflight(@job)

      { path: "/api/v1/app/jobs/#{@job.id}/reset", destroys: ResetJobs::Operation.destruction_summary(@job) }
    end

    def actions_json
      core_inputs = action_eligibility_phase("core_inputs") do
        policy = JobPolicy.new(@user, @job)
        {
          can_manage_execution: policy.manage_execution?,
          can_review: policy.review?,
          can_claim: policy.claim? && @job.claimed_by_user_id.blank?,
          can_unclaim: policy.unclaim? && @job.claimed_by_user_id.present?,
          can_administer: policy.administer?,
          creator: @job.user_id == @user.id,
          mutable_runtime_job: @job.open? && !@job.backlog?
        }
      end
      writable = core_inputs.fetch(:can_manage_execution)
      can_review = core_inputs.fetch(:can_review)
      can_administer = core_inputs.fetch(:can_administer)
      creator = core_inputs.fetch(:creator)
      mutable_runtime_job = core_inputs.fetch(:mutable_runtime_job)

      runtime_inputs = action_eligibility_phase("runtime_worker_availability") do
        configured_agent_providers = (@job.owner_user || @job.user).configured_agent_providers
        {
          active_runtime_work: job_has_active_runtime_work?,
          configured_agent_providers: configured_agent_providers,
          alternate_agent_options: @job.alternate_configured_agent_providers(
            configured_agent_providers: configured_agent_providers
          ),
          planned_execution_override: planned_execution_override_json
        }
      end
      active_runtime_work = runtime_inputs.fetch(:active_runtime_work)
      configured_agent_providers = runtime_inputs.fetch(:configured_agent_providers)
      alternate_agent_options = runtime_inputs.fetch(:alternate_agent_options)
      planned_execution_override = runtime_inputs.fetch(:planned_execution_override)

      retry_restart_actions = action_eligibility_phase("retry_restart") do
        retry_actions = ::App::JobRetryActions.for(@job, can_release_lock: writable && can_administer)
        {
          recovery_decision: retry_actions[:recovery_decision],
          recovery_timeline: retry_actions[:recovery_timeline],
          recovery_action: writable ? retry_actions[:recovery] : nil,
          retry_failed_step_blocker: retry_actions[:failed_step_blocker],
          can_retry: writable && retry_actions[:implementation].present?,
          can_retry_from_failed_step: writable && retry_actions[:failed_step].present?,
          agent_retries: writable ? retry_actions[:agent_retries] : [],
          rerun_graders_action: writable ? retry_actions[:rerun_graders] : nil,
          retry_from_source_action: writable ? retry_actions[:retry_from_source] : nil,
          retry_failed_step_action: writable ? retry_actions[:failed_step] : nil,
          retry_implementation_action: writable ? retry_actions[:implementation] : nil,
          repair_availability: retry_actions[:availability],
          releasable_work_unit_id: retry_actions[:releasable_work_unit_id],
          can_restart: writable && RestartJobs::Operation.preflight(@job).nil?,
          reset_job_action: reset_job_action(writable),
          retry_agent_options: @job.retry_with_agent_providers(
            configured_agent_providers: configured_agent_providers
          )
        }
      end

      runtime_actions = action_eligibility_phase("runtime_controls") do
        {
          can_override_planned_execution: writable && planned_execution_override[:eligible],
          planned_execution_override_blocked_reason: planned_execution_override[:refusal_reason],
          can_start: creator && writable && @job.direct? && mutable_runtime_job && job_runs_count.zero? && !active_runtime_work,
          can_release_from_backlog: writable && @job.backlog? && @job.open? && @job.may_release_from_backlog? && !active_runtime_work,
          # Not offered while a Job is still in triage: it has not been classified
          # yet, and parking it in the backlog only moves it from one place
          # nothing acts on to another. Accept or Reject is the decision that
          # actually needs making.
          can_move_to_backlog: writable && @job.open? && !@job.triaging? && @job.may_move_to_backlog? && !active_runtime_work,
          can_accept_triage: writable && awaiting_triage_decision?,
          can_reject_triage: writable && awaiting_triage_decision?,
          can_retry_pr_ingestion: writable && mutable_runtime_job && @job.external_pr_ingest_blocked? && !active_runtime_work,
          can_cancel: writable && @job.open?,
          can_stop_landing: writable && @job.landing?
        }
      end

      pr_landing_actions = action_eligibility_phase("pr_landing") do
        repair_availability = Repairs::Availability.new(@job)
        # Investigation Jobs share :implemented with the normal approve-and-land
        # pipeline, but reviewing one ends in Close rather than Approve.
        approvable_job = @job.implemented? && !@job.approved? && !@job.investigation?
        has_tracked_pr = @job.pr_number.present? || @job.external_pr_number.present?
        landing_blocker_overridable = writable ? pr_checks_landing_blocker_overridable? : false
        {
          can_poll_feedback: writable && mutable_runtime_job && @job.pr_number.present?,
          can_rebase: writable && mutable_runtime_job && has_tracked_pr &&
            !RebaseWorkflowSelector.active_for_stack?(@job) &&
            !RebaseWorkflowSelector.active_merge_train_for_stack?(@job),
          can_check_mergeability: writable && mutable_runtime_job && has_tracked_pr,
          can_recheck_pr_checks: writable && mutable_runtime_job && has_tracked_pr && @job.pr_checks_state.in?(%w[failing pending]),
          can_approve: can_review && approvable_job && @job.can_add_job_approval?(@user) && repair_availability.approve.available?,
          can_unapprove: can_review && @job.may_unapprove?,
          can_close_investigation: writable && @job.investigation? && @job.implemented?,
          can_reopen: writable && repair_availability.reopen.available?,
          can_unland: writable && Unlanding::Eligibility.enabled? && unland_json(@job)[:state] == "landed",
          can_override_pr_checks_landing_blocker: writable && landing_blocker_overridable,
          can_override_inherited_pr_checks: writable && landing_blocker_overridable,
          rebase_agent_options: alternate_agent_options
        }
      end

      visual_actions = action_eligibility_phase("preview_deploy_visual") do
        visual_review_actionable = (@job.implemented? || @job.approved?) && !active_runtime_work
        visual_diff_actionable = (@job.implemented? || @job.approved? || @job.landing?) && !active_runtime_work
        visual_review_enabled = (visual_review_actionable || visual_diff_actionable) && visual_review_configured?
        {
          can_start_preview: writable && @job.previewable? && preview_project_selection.available?,
          can_deploy: writable && @job.deployable? && deploy_configured?,
          can_run_visual_review: writable && visual_review_enabled && visual_review_actionable,
          can_run_visual_diff: writable && visual_review_enabled && visual_diff_actionable && visual_diff_available?
        }
      end

      coding_local_actions = action_eligibility_phase("coding_local_mode") do
        takeover_blocked_reason = coding_mode_takeover_blocked_reason(writable: writable)
        {
          can_start_chat: writable && source_chat_payload.nil? && discussion_chat.nil?,
          can_open_in_local_mode: writable && Feature.local_mode_enabled? && (@job.implemented? || @job.approved?) && @job.linked_chat_id.nil?,
          can_cancel_local_mode: writable && Feature.local_mode_enabled? && @job.coding?,
          linked_chat_id: @job.linked_chat_id,
          can_open_in_coding_mode: takeover_blocked_reason.nil?,
          open_in_coding_mode_blocked_reason: takeover_blocked_reason
        }
      end

      upstream_actions = action_eligibility_phase("upstream_ref_movement") do
        send_job_upstream_action = send_job_upstream_action_json
        {
          can_send_job_upstream: writable && (send_job_upstream_action&.fetch(:available) || false),
          send_job_upstream_blocked_reason: send_job_upstream_action&.fetch(:blocked_reason)
        }
      end

      misc_actions = action_eligibility_phase("permissions_misc") do
        {
          can_submit_feedback: writable && @job.state.in?(%w[implemented failed no_change_needed]),
          can_mark_valid: writable && (@job.validity_duplicate? || @job.validity_already_implemented?),
          can_claim: core_inputs.fetch(:can_claim),
          can_unclaim: core_inputs.fetch(:can_unclaim),
          can_override_dependencies: can_administer,
          can_view_timeline: can_administer,
          can_view_resource_admission_diagnostics: can_administer,
          can_manage_tags: writable,
          feedback_agent_options: alternate_agent_options
        }
      end

      {
        can_write: writable,
        can_manage_execution: writable,
        can_review: can_review,
        can_administer: can_administer
      }.merge(
        retry_restart_actions,
        runtime_actions,
        pr_landing_actions,
        visual_actions,
        coding_local_actions,
        upstream_actions,
        misc_actions
      )
    end

    def workflow_action_panels
      policy = JobPolicy.new(@user, @job)
      capabilities = {
        can_manage_execution: policy.manage_execution?,
        can_review: policy.review?,
        can_claim: policy.claim?,
        can_administer: policy.administer?
      }
      ::App::UiSlotsPayload.panels_for(
        slot: "job.workflow.actions",
        context: { job: @job, user: @user, capabilities: capabilities }
      )
    end

    def action_eligibility_phase(family, &block)
      PerformanceLogging.phase(
        "job_detail.actions.#{family}",
        job_id: @job.id,
        capture_sql_samples: false,
        &block
      )
    end

    def placement_recommendation_json
      recommendation = @job.placement_recommendation.to_h
      return nil if recommendation.blank?

      recommendation.merge(
        "status" => @job.placement_recommendation_status,
        "compatible_worker_available" => compatible_worker_available(recommendation["capabilities"])
      )
    end

    def planned_execution_override_json
      @planned_execution_override_json ||= begin
        profile = ExecutionPlacementProfile::PROFILES.keys.find do |name|
          ExecutionPlacementProfile.fetch(name).capabilities == @job.planned_execution_requirement.capabilities
        end
        inspection = PlannedExecutionOverrides::Operation.new(
          job: @job, profile: profile || "linux", actor: @user,
          reason: "eligibility check", provenance: "job_ui"
        ).inspect(lightweight: true)
        latest = @job.planned_execution_overrides.order(created_at: :desc, id: :desc).first
        {
          eligible: inspection.eligible,
          refusal_reason: inspection.reason,
          current_profile: profile,
          profiles: ExecutionPlacementProfile::PROFILES.map { |name, value| value.merge("name" => name) },
          # Only worth probing when an override is possible at all; the dialog
          # reads a missing answer as "unknown".
          worker_availability: ExecutionPlacementProfile::PROFILES.keys.to_h { |name|
            check = PlannedExecutionOverrides::Operation.new(job: @job, profile: name, actor: @user, reason: "eligibility check", provenance: "job_ui")
            [ name, inspection.eligible ? check.worker_available? : nil ]
          },
          latest_audit: latest && {
            actor: latest.user.display_name,
            reason: latest.reason,
            provenance: latest.provenance,
            created_at: latest.created_at.iso8601
          }
        }
      end
    end

    def compatible_worker_available(capabilities)
      workflow = Workflow.new(
        trigger_kind: "initial",
        planned_execution_capabilities: capabilities,
        job: @job
      )
      step = Step.new(
        workflow: workflow,
        placement_policy: Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE,
        details: {},
        kind: "prepare"
      )
      !RunQueueResolver.resolve_candidate(workflow: workflow, step: step).blocked?
    rescue StandardError
      nil
    end

    def pr_checks_landing_blocker_overridable?
      reason = @job.landing_queue_blocked_reason.to_h
      key = (reason["key"] || reason[:key]).to_s
      key.in?(%w[pr_checks_failing_inherited pr_checks_failing_base_unknown pr_checks_failing_base_stale]) &&
        @job.landing_blocker_override_key.blank? &&
        @job.landing_blocker_override_used_at.blank?
    end

    # Only uncertain classifier output and investigation-proposed Jobs put the
    # decision in a person's hands. `classifier_pending` is still in flight and
    # `pending_epic_ref` resolves itself when the Epic shows up, so neither
    # wants an Accept/Reject prompt.
    def awaiting_triage_decision?
      @job.awaiting_triage_decision?
    end

    def coding_mode_takeover_blocked_reason(writable:, read_only: false)
      return "You do not have permission to open this Job in Coding Mode." unless writable
      return "Coding Mode is not enabled on this instance." unless Feature.coding_mode_enabled?
      return "Only implemented or approved Jobs can be opened in Coding Mode." unless @job.implemented? || @job.approved? || (@job.coding? && @job.linked_chat_id.present?)
      return "Job does not have a branch yet." if @job.branch_name.blank?
      return JobCodingMode::Takeover::GITHUB_TOKEN_REQUIRED_MESSAGE if @job.repository.user.github_token.blank?
      return "#{@job.slug} has active workflow ownership and cannot be opened in Coding Mode yet." if coding_mode_takeover_incompatible_active_work?(read_only:)

      if @job.linked_chat_id.present?
        existing = ChatSession.find_by(id: @job.linked_chat_id, user_id: @user.id)
        if existing&.coding?
          active_job = Job.visible_to(
            @user,
            scope: Job.where(linked_chat_id: existing.id, state: "coding")
          ).where.not(id: @job.id).first
          return "#{active_job.slug} is already linked to this coding chat." if active_job

          checkout_branch = existing.coding_checkout_branch.to_s
          return nil if checkout_branch.blank? || checkout_branch == @job.branch_name

          checkout_job = Job.visible_to(
            @user,
            scope: Job.where(repository_id: @job.repository_id, branch_name: checkout_branch)
          ).where.not(id: @job.id).first
          return "This chat already has an active coding checkout for #{checkout_job.slug}." if checkout_job

          return "This chat already has an active coding checkout. Cancel it before taking over #{@job.slug}."
        end

        return "#{@job.slug} is already linked to a different chat session."
      end

      nil
    end

    def coding_mode_takeover_incompatible_active_work?(read_only:)
      return true if @job.runs.active.exists?

      workflows = if read_only
        ids = WorkUnits::Ownership.active_workflow_ids([ @job.id ], kinds: WorkDefinitions.first_class_work_unit_kinds)
        Workflow.where(id: ids.to_a)
      else
        @job.active_runtime_workflows
      end
      workflows.any? { |workflow| !workflow.coding_takeover_hold? }
    end

    def paths_json
      {
        job_path: job_path(@job),
        source_path: source_job_path(@job),
        app_detail_path: "/api/v1/app/jobs/#{@job.id}",
        app_source_path: "/api/v1/app/jobs/#{@job.id}/source",
        app_timeline_path: "/api/v1/app/jobs/#{@job.id}/timeline",
        app_start_path: "/api/v1/app/jobs/#{@job.id}/start",
        app_release_from_backlog_path: "/api/v1/app/jobs/#{@job.id}/release_from_backlog",
        app_move_to_backlog_path: "/api/v1/app/jobs/#{@job.id}/move_to_backlog",
        app_accept_triage_path: "/api/v1/app/jobs/#{@job.id}/accept_triage",
        app_override_planned_execution_path: "/api/v1/app/jobs/#{@job.id}/override_planned_execution",
        app_reject_triage_path: "/api/v1/app/jobs/#{@job.id}/reject_triage",
        app_run_again_path: "/api/v1/app/jobs/#{@job.id}/run_again",
        app_restart_path: "/api/v1/app/jobs/#{@job.id}/restart",
        app_cancel_path: "/api/v1/app/jobs/#{@job.id}/cancel",
        app_stop_landing_path: "/api/v1/app/jobs/#{@job.id}/stop_landing",
        app_approve_path: "/api/v1/app/jobs/#{@job.id}/approve",
        app_unapprove_path: "/api/v1/app/jobs/#{@job.id}/unapprove",
        app_close_investigation_path: "/api/v1/app/jobs/#{@job.id}/close_investigation",
        app_reopen_path: "/api/v1/app/jobs/#{@job.id}/reopen",
        app_unland_path: Unlanding::Eligibility.enabled? ? "/api/v1/app/jobs/#{@job.id}/unland" : nil,
        app_poll_feedback_path: "/api/v1/app/jobs/#{@job.id}/poll_feedback",
        app_rebase_path: "/api/v1/app/jobs/#{@job.id}/rebase",
        app_retry_pr_ingestion_path: "/api/v1/app/jobs/#{@job.id}/retry_pr_ingestion",
        app_recheck_pr_checks_path: "/api/v1/app/jobs/#{@job.id}/recheck_pr_checks",
        app_check_mergeability_path: "/api/v1/app/jobs/#{@job.id}/check_mergeability",
        app_resume_path: "/api/v1/app/jobs/#{@job.id}/resume",
        app_tags_path: "/api/v1/app/jobs/#{@job.id}/tags",
        app_claim_path: "/api/v1/app/jobs/#{@job.id}/claim",
        app_owner_path: "/api/v1/app/jobs/#{@job.id}/owner",
        app_dependencies_path: "/api/v1/app/jobs/#{@job.id}/dependencies",
        app_dependency_options_path: "/api/v1/app/jobs/#{@job.id}/dependency_options",
        app_dependency_override_path: "/api/v1/app/admin/jobs/#{@job.id}/dependencies/override",
        app_epic_dependencies_path: "/api/v1/app/jobs/#{@job.id}/epic_dependencies",
        app_stack_base_path: "/api/v1/app/jobs/#{@job.id}/stack_base",
        app_mark_valid_path: "/api/v1/app/jobs/#{@job.id}/mark_valid",
        app_attachments_path: "/api/v1/app/jobs/#{@job.id}/attachments",
        app_start_chat_path: "/api/v1/app/jobs/#{@job.id}/start_chat",
        app_pin_path: "/api/v1/app/jobs/#{@job.id}/pin",
        app_pending_feedback_path: "/api/v1/app/jobs/#{@job.id}/pending_feedback",
        app_open_in_coding_mode_path: "/api/v1/app/jobs/#{@job.id}/open_in_coding_mode",
        app_open_in_local_mode_path: "/api/v1/app/jobs/#{@job.id}/open_in_local_mode",
        app_cancel_local_mode_path: "/api/v1/app/jobs/#{@job.id}/cancel_local_mode",
        app_priority_path: "/api/v1/app/jobs/#{@job.id}/priority",
        app_provider_setting_path: "/api/v1/app/jobs/#{@job.id}/provider_setting",
        app_preview_path: "/api/v1/app/jobs/#{@job.id}/preview",
        app_preview_logs_path: "/api/v1/app/jobs/#{@job.id}/preview/logs",
        app_deploy_path: "/api/v1/app/jobs/#{@job.id}/deploy",
        app_visual_review_path: "/api/v1/app/jobs/#{@job.id}/visual_review",
        app_visual_diff_path: "/api/v1/app/jobs/#{@job.id}/visual_diff",
        app_ref_movement_actions_path: "/api/v1/app/jobs/#{@job.id}/ref_movement_actions",
        admin_resource_admission_path: admin_resource_admission_path
      }
    end

    def unland_json(job)
      @unland_json ||= begin
        rollback = unland_audit[:latest]
        state = if unland_audit[:successful]
          "reverted"
        elsif rollback&.failed?
          "failed"
        elsif rollback && !rollback.state.in?(Job::TERMINAL_STATES + %w[failed])
          "in_progress"
        elsif Unlanding::Eligibility.enabled? && job.closed? && Job::SUCCESSFUL_CLOSURE_REASONS.include?(job.closure_reason) && job.landed_sha.present?
          "landed"
        end
        { available: Unlanding::Eligibility.enabled?, state:, rollback_job: rollback_reference_json(rollback) }
      end
    end

    def unland_audit
      @unland_audit ||= begin
        attempts = @job.rollback_jobs.to_a
        attempts.concat(@job.epic.rollback_jobs.to_a) if @job.epic_id.present?
        attempts.sort_by! { |attempt| [ attempt.created_at, attempt.id ] }.reverse!
        {
          latest: attempts.first,
          successful: attempts.find { |attempt| attempt.closed? && Job::SUCCESSFUL_CLOSURE_REASONS.include?(attempt.closure_reason) }
        }
      end
    end

    def timeline_event_json(event)
      workflow = timeline_workflow(event.ref)
      {
        at: iso8601(event.at),
        kind: event.kind.to_s,
        source: event.source,
        transition_source: event.transition_source,
        title: event.title,
        detail: event.detail,
        ref: event.ref,
        ref_label: timeline_ref_label(event.ref, workflow: workflow),
        workflow_path: workflow ? workflow_navigation_path(workflow, page: timeline_workflow_navigation_page(workflow)) : nil
      }
    end

    def preload_timeline_workflows(events)
      workflow_ids = events.filter_map { |event| timeline_workflow_id(event.ref) }.uniq
      @timeline_workflows = if workflow_ids.empty?
        {}
      else
        Workflow
          .where(id: workflow_ids)
          .select(:id, :job_id, :trigger_kind, :state, :created_at)
          .index_by(&:id)
      end
    end

    def timeline_workflow(ref)
      workflow_id = timeline_workflow_id(ref)
      return unless workflow_id

      @timeline_workflows ||= {}
      @timeline_workflows.fetch(workflow_id) do
        @timeline_workflows[workflow_id] = Workflow
          .select(:id, :job_id, :trigger_kind, :state, :created_at)
          .find_by(id: workflow_id)
      end
    end

    def timeline_workflow_id(ref)
      return unless ref.is_a?(Hash)

      workflow_id = ref[:workflow_id] || ref["workflow_id"]
      return if workflow_id.blank?

      workflow_id.to_i
    end

    def timeline_workflow_navigation_page(workflow)
      return unless workflow.job_id == @job.id

      @timeline_workflow_navigation_pages ||= {}
      @timeline_workflow_navigation_pages.fetch(workflow.id) do
        newer_count = Workflow
          .where(job_id: @job.id)
          .where("created_at > :created_at OR (created_at = :created_at AND id > :id)", created_at: workflow.created_at, id: workflow.id)
          .count
        @timeline_workflow_navigation_pages[workflow.id] = (newer_count / WORKFLOWS_PER_PAGE) + 1
      end
    end

    def timeline_ref_label(ref, workflow:)
      return if ref.blank?
      return workflow.slug if workflow
      return unless ref.is_a?(Hash)

      workflow_id = ref[:workflow_id] || ref["workflow_id"]
      workflow_id ? "WF-#{workflow_id}" : nil
    end

    def owner_json(user)
      return unless user

      {
        id: user.id,
        display_name: user.display_name,
        profile_path: profile_path(user)
      }
    end

    def job_start_blocked_reason
      job_start_blocked_data[:reason]
    end

    def job_start_blocked_at
      job_start_blocked_data[:at]
    end

    def job_start_blocked_next_check_at
      job_start_blocked_data[:next_check_at]
    end

    def job_start_blocked_count
      job_start_blocked_data[:count]
    end

    def job_start_blocked_details
      job_start_blocked_data[:details]
    end

    def job_start_blocked_breakdown
      return nil unless job_start_blocked_reason == StepDispatcher::ADMISSION_BLOCK_REASON

      details = job_start_blocked_details
      return nil unless details.is_a?(Hash)

      AdmissionDiagnostics::Breakdown.for(details)
    end

    def workflow_for_start_blocked
      @workflow_for_start_blocked ||= WorkUnitMember
        .joins(:work_unit)
        .where(job_id: @job.id, work_units: { state: "blocked" })
        .includes(work_unit: :workflow)
        .reorder("work_units.updated_at DESC", "work_units.id DESC")
        .map { |member| member.work_unit.workflow }
        .compact
        .first
    end

    def job_start_blocked_data
      @job_start_blocked_data ||= begin
        work_unit_data = job_work_unit_blocked_data
        return work_unit_data if work_unit_data[:reason].present?

        workflow_for_start_blocked ? WorkUnits::StartBlock.for(workflow_for_start_blocked).data : {}
      end
    end

    def job_work_unit_blocked_data
      @job_work_unit_blocked_data ||= WorkUnits::Ownership.blocked_data_by_job_id([ @job.id ]).fetch(@job.id, {})
    end

    def summary_state(job)
      return App::Presentation.job_summary_state(job) if job.closed?
      return "repairing" if job.failed? && active_repair_work_for_job
      return job.state if job.landing?
      return "running" if job_running_runtime_work?
      return "paused" if job_apparently_paused?(job)

      job.state
    end

    def job_apparently_paused?(job)
      return false if job_running_runtime_work?
      # Reuses job_work_unit_blocked_data (already fetched for
      # start_blocked_reason display) instead of issuing a separate
      # Ownership query; WorkUnits::StartBlock.pause_reason? resolves the
      # reason to canonical form and checks it against the same
      # PAUSE_BLOCKED_REASONS allowlist the "Paused" smart folder uses, so
      # an admission_control/resource_safety/etc. block doesn't read as
      # "paused" here either. See App::DashboardPayload#workflow_pause_artifact?.
      return true if WorkUnits::StartBlock.pause_reason?(job_work_unit_blocked_data[:reason])
      return false if job_has_active_runtime_work?

      workflow = job.latest_workflow
      workflow&.running? && !workflow.landing_workflow? &&
        WorkUnits::StartBlock.pause_reason?(WorkUnits::StartBlock.for(workflow).reason)
    end

    def job_running_runtime_work?
      return @job_running_runtime_work if defined?(@job_running_runtime_work)

      @job_running_runtime_work = PerformanceLogging.phase("job_detail.job.running_runtime_work", job_id: @job.id) do
        job_active_run_states.include?("running") || active_work_units_for_job.any?(&:running?)
      end
    end

    def pr_url(number)
      return if number.blank?

      "https://github.com/#{@job.repository.owner}/#{@job.repository.name}/pull/#{number}"
    end

    def pr_checks_json
      state = @job.pr_checks_state.to_s.presence
      return nil unless state

      sha = @job.pr_checks_sha.to_s.presence
      {
        state: state,
        sha: sha,
        base_sha: @job.pr_checks_base_sha.to_s.presence,
        short_sha: sha&.first(7),
        checked_at: iso8601(@job.pr_checks_checked_at),
        checks_url: @job.pr_number.present? ? "#{pr_url(@job.pr_number)}/checks" : nil,
        # Why the checks are red, not just that they are: which checks fail here,
        # which of those are already red on the base, and what the base was. An
        # operator (or an agent) deciding whether this Job is at fault needs the
        # comparison, not the verdict alone.
        attribution: pr_check_attribution_json
      }.compact
    end

    def pr_check_attribution_json
      return nil unless @job.pr_checks_state == "failing"

      PrCheckAttribution.for(@job)&.to_h
    end

    def issue_url
      return if @job.issue_number.blank?

      "https://github.com/#{@job.repository.owner}/#{@job.repository.name}/issues/#{@job.issue_number}"
    end

    def iso8601(value)
      value&.iso8601
    end

    def preview_env_json
      env = latest_preview_environment
      return nil unless env

      base_domain = ENV.fetch("SYRUS_PREVIEW_BASE_DOMAIN", "lvh.me")
      {
        id: env.id,
        state: env.state,
        url: env.running? ? env.preview_url(base_domain) : nil,
        expires_at: env.expires_at&.iso8601,
        error_message: env.error_message,
        error_reason: env.error_reason,
        project_id: env.project_id,
        project_label: preview_project_selection.choice(env.project_id)&.label
      }
    end

    def preview_project_selection
      @preview_project_selection ||= PerformanceLogging.phase("job_detail.preview_projects", job_id: @job.id) do
        App::PreviewProjectsSnapshot.for_job(@job)
      end
    end

    def latest_preview_environment
      @latest_preview_environment ||= begin
        active = @job.preview_environments.active.reorder(created_at: :desc, id: :desc).first
        active || @job.preview_environments.reorder(created_at: :desc, id: :desc).first
      end
    end

    def deploy_workflow_json
      workflow = @job.workflows.where(trigger_kind: "deploy").reorder(created_at: :desc, id: :desc).first
      return nil unless workflow

      {
        id: workflow.id,
        state: workflow.state,
        failure_reason: workflow.failure_reason,
        created_at: iso8601(workflow.created_at),
        started_at: iso8601(workflow.started_at),
        finished_at: iso8601(workflow.finished_at),
        outputs: workflow.artifact("deploy_outputs") || {},
        path: "#{job_path(@job)}?tab=workflows#workflow-#{workflow.id}"
      }
    end

    def deploy_configured?
      return @deploy_configured unless @deploy_configured.nil?

      @deploy_configured = local_syrus_yml_config&.deploy.present?
    end

    def preview_provider_configured?
      return @preview_provider_configured unless @preview_provider_configured.nil?

      @preview_provider_configured = Syrus::Plugin::PreviewProvider.configured? || local_syrus_yml_config&.preview.present?
    end

    # Mirrors preview_provider_configured?'s read-the-local-bare-clone
    # approach (no GitHub API call on every job-detail render), but unlike
    # preview, visual_review defaults to enabled whenever the repo hasn't
    # overridden it — so a missing/unreadable .syrus.yml or an absent local
    # clone falls back to `true` instead of `false`. This mirrors
    # the browser plugin's repository-plan resolution order, which its judge
    # contribution uses to decide whether the automatic loop runs at all.
    def visual_review_configured?
      return @visual_review_configured unless @visual_review_configured.nil?

      enabled = local_syrus_yml_config&.visual_review&.enabled
      @visual_review_configured = enabled.nil? ? true : enabled
    end

    def visual_diff_available?
      artifact_workflows_matching(
        "visual_review_iterations",
        trigger_kinds: %w[initial retry pr_comment chat_feedback manual_visual_review]
      ).any? do |workflow|
        Array(workflow.artifact("visual_review_iterations")).any? do |iteration|
          Array(iteration["artifacts"]).any? { |artifact| artifact.is_a?(Hash) && artifact["image_url"].present? }
        end
      end
    end

    # Job detail is a latency-sensitive request path. It reads an
    # authorization-scoped durable snapshot and schedules a refresh on a miss;
    # it never resolves a remote repository ref inline.
    def local_syrus_yml(user = @user || @job.user)
      @local_syrus_yml ||= {}
      @local_syrus_yml.fetch(user&.id) do
        metadata = { job_id: @job.id, repository_id: @job.repository_id }
        @local_syrus_yml[user&.id] = PerformanceLogging.phase("job_detail.repository_config", metadata) do
          cache = RepoDefaultBranchSyrusYmlCache.new(repository: @job.repository, user: user)
          lookup = cache.lookup
          metadata[:source] = lookup.source
          metadata[:revision] = lookup.revision
          metadata[:refresh_enqueued] = cache.enqueue_refresh unless lookup.result
          lookup.result || RepoDefaultBranchSyrusYml::Result.new(
            config: nil, source: "none", note: "refresh pending", outcome: :unavailable
          )
        end
      end
    end

    def local_syrus_yml_config
      local_syrus_yml.config
    end
  end
end
