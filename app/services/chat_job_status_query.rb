class ChatJobStatusQuery
  JOB_PROPOSAL_KINDS = ChatAssociatedJobs::PROPOSAL_KINDS
  PENDING_PROPOSAL_KINDS = (JOB_PROPOSAL_KINDS + %w[epic]).freeze

  def self.call(chat_session, user: chat_session.user)
    new(chat_session, user:).call
  end

  # The tracked Jobs' items alone, without the pending proposals and plugin
  # extensions `call` adds -- for a caller after one Job's item.
  def self.items(chat_session, user: chat_session.user)
    new(chat_session, user:).items
  end

  def initialize(chat_session, user:)
    @chat_session = chat_session
    @user = user
  end

  def call
    payload = {
      pending_proposals: pending_proposals_json,
      items: job_status_items
    }
    extensions = extension_payload
    payload[:extensions] = extensions if extensions.present?
    payload
  end

  def items
    job_status_items
  end

  private

  def extension_payload
    Syrus::Plugin::ChatIntegration.contributions(:job_status_extensions).each_with_object({}) do |provider, payload|
      contribution = Syrus::PluginInvocation.value(Syrus::PluginInvocation.call(
        extension_point: :chat_job_status_extension, provider:, operation: :payload, on_decline: {}
      ) { provider.payload(chat_session: @chat_session, jobs: @visible_jobs || []) })
      payload.merge!(contribution)
    end
  end

  def pending_proposals_json
    @chat_session.proposals
      .proposed
      .where(parent_proposal_id: nil, kind: PENDING_PROPOSAL_KINDS)
      .includes(:message_anchors, :dependency_edges)
      .order(created_at: :desc, id: :desc)
      .map { |proposal| App::ChatMessagePayload.job_status_proposal_json(proposal) }
  end

  def job_status_items
    proposals = @chat_session.proposals
      .confirmed
      .includes(job: :repository, epic: [])
      .to_a

    epic_proposals = proposals.select(&:epic?)
    job_proposals  = proposals.select { |p| JOB_PROPOSAL_KINDS.include?(p.kind) }

    epic_proposal_ids = epic_proposals.map(&:id).to_set
    epic_children     = Hash.new { |h, k| h[k] = [] }
    standalone_jobs   = []

    job_proposals.each do |proposal|
      if proposal.parent_proposal_id && epic_proposal_ids.include?(proposal.parent_proposal_id)
        epic_children[proposal.parent_proposal_id] << proposal
      else
        standalone_jobs << proposal
      end
    end

    proposal_job_ids = job_proposals.filter_map { |p| p.job&.id }.to_set
    # Direct Jobs linked to this chat are associated by definition, so no
    # intersection with ChatAssociatedJobs is needed.
    direct_jobs = Job.where(linked_chat_id: @chat_session.id, kind: "direct")
       .includes(:repository)
       .where.not(id: proposal_job_ids)
       .to_a

    jobs = job_proposals.filter_map(&:job) + direct_jobs
    @visible_job_ids = Job.visible_to(@user).where(id: jobs.map(&:id)).pluck(:id).to_set
    @visible_jobs = jobs.select { |job| @visible_job_ids.include?(job.id) }
    preload_runtime_state!(@visible_jobs)

    result = []

    epic_proposals.each do |epic_proposal|
      epic = epic_proposal.epic
      next unless epic

      children_proposals = epic_children[epic_proposal.id]
      child_items        = children_proposals.filter_map { |p| build_job_item(p) }
                             .sort_by { |c| c[:updated_at] }.reverse
      done_count         = child_items.count { |child| child.dig(:work_status, :outcome).in?(%w[merged success]) }
      landing            = child_items.any? { |child| child.dig(:work_status, :effective_state) == "landing" }
      latest_updated_at  = child_items.map { |c| c[:updated_at] }.max || epic.updated_at.iso8601

      result << {
        kind:              "epic",
        epic_id:           epic.id,
        slug:              epic.slug,
        title:             epic.title,
        state:             epic.state,
        work_status:       App::WorkStatus.epic(epic.state, landing:),
        progress:          { done: done_count, total: child_items.size },
        children:          child_items,
        latest_updated_at: latest_updated_at
      }
    end

    standalone_jobs.each do |proposal|
      item = build_job_item(proposal)
      result << item if item
    end

    direct_jobs.each do |job|
      result << (job_visible?(job) ? build_job_hash(job) : restricted_job_hash)
    end

    result.sort_by { |item| item[:latest_updated_at] || item[:updated_at] || "" }.reverse
  end

  def preload_runtime_state!(jobs)
    jobs = jobs.compact.uniq(&:id)
    job_ids = jobs.reject(&:closed?).map(&:id)

    @active_workflows_by_job_id = WorkUnits::Ownership.active_workflows_by_job_id(job_ids)

    workflow_ids = @active_workflows_by_job_id.values.map(&:id)
    @current_steps_by_workflow_id = current_steps_by_workflow_id(workflow_ids)

    @statuses = ChatJobWorkStatus.new(jobs)
  end

  def build_job_item(proposal)
    job = proposal.job
    return nil unless job

    job_visible?(job) ? build_job_hash(job) : restricted_job_hash
  end

  def job_visible?(job)
    @visible_job_ids.include?(job.id)
  end

  def restricted_job_hash
    { kind: "restricted_job", updated_at: @chat_session.updated_at.iso8601 }
  end

  def build_job_hash(job)
    status = @statuses.for(job, workflow: active_workflow_for(job))
    {
      kind:          "job",
      job_id:        job.id,
      slug:          job.slug,
      title:         job.title,
      state:         job.state,
      work_status:   status,
      workflow_step: current_workflow_step(job),
      active_workflow: active_workflow_hash(job),
      pr_number:     job.pr_number,
      pr_url:        job_pr_url(job),
      blocker:       blocker_for(job, status),
      updated_at:    job.updated_at.iso8601
    }
  end

  def current_workflow_step(job)
    workflow = active_workflow_for(job)
    return nil unless workflow

    step = @current_steps_by_workflow_id&.fetch(workflow.id, nil)
    step ? step.kind : workflow.trigger_kind
  end

  def active_workflow_hash(job)
    workflow = active_workflow_for(job)
    return nil unless workflow

    {
      id: workflow.id,
      slug: workflow.slug,
      state: workflow.state,
      trigger_kind: workflow.trigger_kind,
      step: current_workflow_step(job)
    }
  end

  def active_workflow_for(job)
    @active_workflows_by_job_id&.fetch(job.id, nil)
  end

  def job_pr_url(job)
    return nil if job.pr_number.blank?

    "https://github.com/#{job.repository.slug}/pull/#{job.pr_number}"
  end

  def blocker_for(job, status)
    if status[:effective_state] == "implemented" && job.approved_at.nil? && active_workflow_for(job).nil?
      { reason: "awaiting_review", description: "Waiting for PR review and approval" }
    elsif status[:blocker] == "landing_failed"
      { reason: "landing_failed", description: "Auto-merge failed; check the landing queue" }
    elsif status[:blocker] == "dependency_failed"
      { reason: "dependency_failed", description: "A dependency job failed to complete successfully" }
    end
  end

  def current_steps_by_workflow_id(workflow_ids)
    return {} if workflow_ids.empty?

    # Sorted in Ruby: ORDER BY across a workflow_id IN list filesorts whole
    # steps rows, whose details carry grader output (see Workflows::StepPreloader).
    active_steps = steps_in_order(Step.where(workflow_id: workflow_ids, state: %w[ queued running ]))
      .each_with_object({}) { |step, result| result[step.workflow_id] ||= step }

    missing_workflow_ids = workflow_ids - active_steps.keys
    return active_steps if missing_workflow_ids.empty?

    steps_in_order(Step.where(workflow_id: missing_workflow_ids))
      .each_with_object(active_steps) { |step, result| result[step.workflow_id] = step }
  end

  def steps_in_order(scope)
    scope.reorder(nil).to_a.sort_by { |step| [ step.workflow_id, step.position, step.id ] }
  end
end
