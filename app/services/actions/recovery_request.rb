module Actions
  # The palette can only open a review. Construct every pending action from
  # fresh owner records, never from a submitted action payload.
  class RecoveryRequest
    Provider = Providers::Recovery
    class Stale < StandardError; end

    def initialize(user, key, target, fields)
      @user, @key, @target, @fields = user, key, target, fields
      raise Stale unless Provider.allowed?(user) && Provider.enabled?(key)
      type = target&.fetch(:type)
      return if Provider::TYPES.fetch(key).nil? && !target

      raise Stale unless type && Provider.target_types(key).include?(type) && target[:id].match?(/\A[1-9]\d{0,17}\z/)
      @record = Provider.scope(key, user, type).find(target[:id])
      raise Stale unless Provider.revision(record) == target[:revision]
      return unless type == "job"

      raise Stale unless Provider.visible?(key, record, user) && Provider.availability(key, record) == true
    end

    def review
      @review ||= begin
        details = BUILDERS.fetch(key).call(self)
        details = { job_id: record.id, state: record.state, branch: record.branch_name, pr_number: record.pr_number || record.external_pr_number }.merge(details) if Provider::JOBS.include?(key)
        details.compact.as_json
      end
    end

    # Only a signed, short-lived preview can be submitted. The durable
    # confirmation checks its evidence again, independently of that expiry.
    def digest
      Digest::SHA256.hexdigest([ user.id, key, target&.values_at(:type, :id, :revision), review, reason ].to_json)
    end

    def submit!(token)
      raise Stale unless verifier.verified(token, purpose: "recovery") == digest
      return queue_reset! if key == "reset_workspace"

      user.with_lock do
        raise Stale unless Provider.allowed?(user) && Provider.enabled?(key)
        raise Stale if record && Provider.revision(record.reload(lock: true)) != target[:revision]
        nonce = Digest::SHA256.hexdigest(token)
        existing = ChatPendingAction.find_by(user:, deduplication_key: nonce)
        return existing.chat_session_id if existing

        chat = @coding_chat || ChatSession.create!(user:, title: I18n.t("recovery_actions.title"), last_message_at: Time.current)
        if @coding_chat
          chat.lock!
          raise Stale if chat.pending_actions.where(action: %w[emergency_land complete_implement_step], state: %w[queued pending confirming]).exists?
        end
        guard = { target:, digest:, fields: @fields }
        chat.pending_actions.create!(action: key, state: "pending", reason:, requested_by: "operator",
          deduplication_key: nonce, payload: review.merge("recovery_guard" => guard))
        chat.id
      end
    end

    def preview
      { details: review, token: verifier.generate(digest, purpose: "recovery", expires_in: 5.minutes) }
    end

    def self.revalidate!(action)
      guard = action.payload.fetch("recovery_guard")
      request = new(action.user.reload, action.action, guard["target"]&.symbolize_keys, guard.fetch("fields"))
      raise Stale unless request.review == action.payload.except("recovery_guard") && request.digest == guard["digest"] && action.reason == guard.dig("fields", "reason")
    rescue Stale, ActiveRecord::RecordNotFound, ArgumentError, RepositoryContent::Error, GithubCredentialsUnavailable, Octokit::Error, Faraday::Error
      raise PendingActions::PreconditionMoot.new(I18n.t("recovery_actions.stale"), reason_code: "recovery_target_changed")
    end

    attr_reader :record, :key, :user

    def required(name)
      value = @fields[name.to_s]
      raise Stale unless value.is_a?(String) && value.present? && value.length <= 2000

      value
    end

    def reason = required(:reason)

    def number(name)
      value = required(name)
      raise Stale unless value.match?(/\A[1-9]\d{0,17}\z/)

      value.to_i
    end

    def train(eject: nil)
      train = Repairs::Train.latest(record)
      raise Stale unless train && train.id == number(:train_id)

      repair = Repairs::Train.new(train, eject:)
      repair.verify!(user)
      { train_id: train.id, heads: repair.heads, members: repair.identity, eject: }
    end

    def emergency
      @coding_chat = Provider.coding_chats(user).find(number(:chat_id))
      raise Stale unless @coding_chat.repository_id == record.repository_id &&
        EmergencyLand::Eligibility.call(chat_session: @coding_chat, job: record).eligible?
      { chat_session_id: @coding_chat.id, repository_id: record.repository_id, branch_name: record.branch_name, head_sha: head }
    end

    def head
      raise Stale if record.branch_name.blank?

      RepositoryContent.for(record.repository, user: record.user).resolve(record.branch_name, max_age: 0).id
    end

    def divergence
      workflow = record.workflows.find(number(:workflow_id))
      raise Stale if workflow.artifact("branch_divergence").blank? || workflow.artifact("branch_divergence_recovery").present?

      evidence = BranchDivergenceResolutionEvidence.for(job: record, workflow:)
      raise Stale unless evidence["remote_sha"].present? && evidence["remote_sha"] == head &&
        evidence["branch"] == record.branch_name && evidence.dig("current_pr", "head_sha") == evidence["remote_sha"]
      if key == "replace_pr_branch_with_workflow_output"
        raise Stale unless evidence["workflow_local_sha"].present? && evidence.dig("branch_divergence", "remote_sha") == evidence["remote_sha"]
      end
      if key == "adopt_current_pr_head"
        raise Stale unless (record.mergeability_head_sha.presence || record.pr_checks_sha) == evidence["remote_sha"]
      end
      { workflow_id: workflow.id, evidence: evidence.slice("remote_sha", "workflow_local_sha", "branch").merge("base_sha" => evidence.dig("current_pr", "base_sha")) }
    end

    def provider
      name = required(:provider)
      raise Stale unless AgentProviders.provider_keys.map(&:to_s).include?(name)

      { user_id: record.id, provider: name }
    end

    def run
      run = record.runs.find(number(:run_id))
      raise Stale unless run.queued? && (run.workflow.queued? || run.workflow.running?)

      { run_id: run.id, workflow_id: run.workflow.id }
    end

    def reenqueue
      return run if @fields["workflow_id"].blank?

      raise Stale if @fields["run_id"].present?
      workflow = RecoveryWork.waiting_workflows.where(job_id: record.id).find(number(:workflow_id))
      raise Stale unless record.active_runtime_workflows.include?(workflow) && workflow.first_step.awaiting_run?

      { workflow_id: workflow.id, first_step_id: workflow.first_step.id }
    end

    def eligible(result)
      raise Stale unless result.eligible?

      result.affected_ids
    end

    def evidence
      if target[:type] == "classification"
        return { evidence_type: "run_failure_classification", classification: record.classification, run_id: record.run_id }
      end

      raise Stale if Provider.structured_quota?(record)

      { evidence_type: "provider_availability_evidence", provider: record.provider, state: record.status, user_id: record.user_id }
    end

    def workspace
      raise Stale unless record.repository && record.repository.archived_at.nil? && record.coding_checkout_branch.present? &&
        !record.turn_in_flight? && !record.shell_command_in_flight? && required(:head_sha).match?(/\A[0-9a-f]{40}\z/) &&
        required(:confirmation) == "RESET WORKSPACE"

      { chat_id: record.id, repository_id: record.repository_id, branch: record.coding_checkout_branch,
        head_sha: required(:head_sha), default_branch: record.repository.default_branch }
    end

    BUILDERS = {
      "rebuild_merge_train" => ->(r) { r.train },
      "eject_train_member" => ->(r) { r.train(eject: r.record.id) },
      "emergency_land" => ->(r) { r.emergency },
      "force_landing_recheck" => ->(r) {
        raise Stale unless r.record.pr_number || r.record.external_pr_number

        { observed_blocker: r.record.landing_queue_blocked_reason,
          observed_state: r.record.attributes.slice("state", "pr_number", "pr_checks_state", "mergeability_head_sha") }
      },
      "wake_landing_queue" => ->(_) { {} },
      "reconcile_job_state" => ->(r) {
        mode = r.required(:mode)
        raise Stale unless PendingActions::ReconcileJobState::MODES.include?(mode)

        result = RepairPreflight.reconcile_job_state(job: r.record, mode:)
        { mode:, affected: r.eligible(result), target_state: result.target_state, operation: result.operation }
      },
      "hold_job_relaunches" => ->(_) { {} },
      "retry_from_current_pr_branch" => ->(r) { r.divergence },
      "clear_provider_circuit" => ->(r) { r.provider.merge(positive_evidence: r.required(:positive_evidence), mode: "clear") },
      "repair_queue_affinity" => ->(r) {
        target = r.run
        dead = RecoveryWork.dead_queues(r.record).find { |row| row.run_id == target[:run_id] }
        raise Stale unless dead

        target.merge(queue_name: dead.queue_name)
      },
      "wake_provider_admission" => ->(r) {
        target = r.provider
        target.merge(observed_preview: ProviderAdmissionWakeup.preview(provider: target[:provider], user: r.record).as_json)
      },
      "adopt_current_pr_head" => ->(r) { r.divergence },
      "replace_pr_branch_with_workflow_output" => ->(r) {
        raise Stale unless r.required(:confirmation) == "REPLACE PR BRANCH"

        r.divergence.merge(destructive_confirmation: r.required(:confirmation))
      },
      "rerun_ci_repair" => ->(r) {
        pr = GithubClient.for(repository: r.record.effective_pr_repository, user: r.record.user)
          .pull_request(r.record.effective_pr_repository.slug, r.record.pr_number || r.record.external_pr_number, bypass_cache: true)
        raise Stale unless pr&.state == "open" && pr.head&.sha.present?

        { observed_head_sha: pr.head.sha, clear_handled_sha: true }
      },
      "reset_workspace" => ->(r) { r.workspace },
      "cancel_stale_work" => ->(r) {
        affected = r.eligible(RepairPreflight.cancel_stale_work(job: r.record, workflow_ids: [], run_ids: []))
        affected.slice(:workflow_ids, :run_ids).merge(reconcile: true)
      },
      "base_refresh_retry_job" => ->(r) {
        source = r.number(:workflow_id)
        result = BaseRefreshRetryEligibility.call(job: r.record, source_workflow_id: source)
        raise Stale unless result.eligible?

        { source_workflow_id: source, checkpoint_id: result.checkpoint.id, head_sha: result.checkpoint.commit_sha, reason: r.reason }
      },
      "retire_terminal_work_unit" => ->(r) {
        { work_unit_id: r.record.id, affected: r.eligible(RepairPreflight.terminal_work_unit(work_unit: r.record)) }
      },
      "reenqueue_work" => ->(r) { r.reenqueue },
      "force_state_transition" => ->(r) {
        event = r.required(:event)
        raise Stale unless JobStateRepair::ForceTransition::ALLOWED_EVENTS.include?(event) && r.record.public_send("may_#{event}?")

        { event: }
      },
      "repair_provider_circuit_evidence" => ->(r) {
        status = r.required(:repair_status)
        raise Stale unless ProviderCircuitEvidenceRepair::REPAIR_STATUSES.include?(status)

        r.evidence.merge(evidence_id: r.record.id, repair_status: status)
      }
    }.freeze

    private

    attr_reader :target

    def verifier = Rails.application.message_verifier(:recovery_actions)

    def queue_reset!
      chat = record
      user.with_lock do
        chat.lock!
        raise Stale unless Provider.allowed?(user) && Provider.enabled?(key) && Provider.revision(chat) == target[:revision]

        chat.save!
        audit = AdminAction.log!(user:, action: "request_workspace_reset", params: review.merge(reason:))
        queue = chat.workspace_storage_key.present? ? "resume-#{chat.workspace_storage_key}" : "chat"
        raise Stale unless RecoveryWorkspaceResetJob.set(queue:).perform_later(chat.id, audit.id, Provider.revision(chat))
      end
      chat.id
    end
  end
end
