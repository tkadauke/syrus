module Actions
  # Explicit discovery and lookup share the same relations. Apply visibility,
  # ownership and command-specific constraints before limiting picker results.
  # The selected Job still goes through the owner's live policy before use.
  class JobCandidates
    def initialize(owner, context)
      @owner, @context, @user = owner, context, context.user
      @visible = owner.scope
      @managed = owner.managed
      @writable = Repository.writable_by(@user).select(:id)
    end

    def discover
      return {} unless @visible.exists?

      # One round trip for the command list. Commands with the same scope
      # (e.g. priority and provider) share an existence check.
      scopes = relations
      return {} if @context.cancelled?

      checks = scopes.values.uniq
      flags = @visible.pick(*checks.map { |jobs| jobs.select(:id).arel.exists })
      return {} unless flags

      available = checks.zip(flags).to_h
      scopes.each_with_object({}) do |(key, jobs), statuses|
        flag = available.fetch(jobs)
        status = flag == true || flag == 1 || @blocked[key]&.call
        statuses[key] = status if status
      end
    end

    def lookup(key, query)
      @owner.search(relations(only: key).fetch(key) { Job.none }, query).limit(@context.limit)
    end

    private

    def relations(only: nil)
      @blocked = {}
      pins = @user.job_pins.select(:job_id)
      rows = {
        "identifier" => @visible, "link" => @visible,
        "pin" => @visible.where.not(id: pins), "unpin" => @visible.where(id: pins),
        "claim" => @visible.where(claimed_by_user_id: nil, repository_id: @writable),
        "release" => @visible.where(claimed_by_user_id: @user.id)
      }
      rows["owner"] = @visible if @user.admin?
      return rows if only && rows.key?(only)
      return rows unless @managed.exists?

      rows.merge!(%w[priority provider addDependency addEpicDependency stack stuck].index_with(@managed))
      files = Document.where(attachable_type: "Job").select(:attachable_id)
      full = files.group(:attachable_id).having("COUNT(*) >= ?", Document::MAX_ATTACHMENTS_PER_JOB)
      feedback = @managed.where(state: %w[implemented failed])
      active = WorkUnitMember.joins(:work_unit).where(work_units: { kind: "chat_feedback", state: WorkUnits::Ownership::ACTIVE_STATES })
      @blocked["feedback"] = -> { I18n.t("job_actions.feedback_active") if feedback.exists? }
      @blocked["attach"] = -> { I18n.t("job_actions.full") }
      removable = JobDependency.manual.where(depends_on_job_id: @visible.select(:id))
      epics = JobDependency.manual.where(depends_on_epic_id: Epic.accessible_to(@user).select(:id))
      removable_jobs = @managed.where(id: removable.select(:job_id))
      rows.merge!(
        "feedback" => feedback.where.not(id: active.select(:job_id)),
        "answer" => @managed.where(id: AgentQuestion.active.joins(:run).select("runs.job_id")),
        "addTag" => @managed.where(user_id: @user.id).or(@managed.where(repository_id: @writable)),
        "removeTag" => @managed.where(id: JobTag.where(tag_id: @user.tags.select(:id)).select(:job_id)),
        "valid" => @managed.where(validity: %w[duplicate already_implemented]),
        "attach" => @managed.where.not(id: full), "detach" => @managed.where(id: files),
        "removeDependency" => removable_jobs,
        "replace" => removable_jobs,
        "removeEpicDependency" => @managed.where(id: epics.select(:job_id)),
        "assignEpic" => @managed.where(epic_id: nil, investigation: false, repository_id: @writable).where.not(kind: "main_grader"),
        "removeEpic" => @managed.where(epic_id: Epic.where(repository_id: @writable).select(:id)),
        "track" => @managed.where.not(state: %w[closed approved landing])
      )
      add_chats(rows) if !only || %w[discussion failure].include?(only)
      rows["plan"] = rows["unland"] = reversible if (!only || %w[plan unland].include?(only)) && Unlanding::Eligibility.enabled?
      add_moves(rows) if !only || only == "move"
      rows
    end

    def add_chats(rows)
      chats = ChatAttachment.joins(:chat_session).merge(ChatSession.active).where(attachable_type: "Job")
      proposals = ChatProposal.where.not(job_id: nil).select(:job_id)
      epic_proposals = ChatProposal.where.not(epic_id: nil).select(:epic_id)
      unlinked = @managed.where.not(id: chats.select(:attachable_id)).where.not(id: proposals)
      rows["discussion"] = unlinked.where(epic_id: nil).or(unlinked.where.not(epic_id: epic_proposals))

      # Match Job#discussion_chat, including when only a later attachment
      # belongs to an accessible chat.
      first = chats.where("chat_attachments.attachable_id = jobs.id").order(:attached_at, :id).select(:chat_session_id).limit(1)
      accessible = @user.accessible_chat_sessions.active.select("chat_sessions.id")
      rows["failure"] = @managed.where(state: "failed").where(
        "jobs.id NOT IN (?) OR (#{first.to_sql}) IN (?)", chats.select(:attachable_id), accessible
      )
    end

    def reversible
      active = Job::STATES - (Job::TERMINAL_STATES + %w[failed])
      blockers = Job.where(state: active).or(Job.where(state: "closed", closure_reason: Job::SUCCESSFUL_CLOSURE_REASONS))
      landed = @managed.where(state: "closed", closure_reason: Job::SUCCESSFUL_CLOSURE_REASONS).where.not(landed_sha: [ nil, "" ])
        .where.not(id: blockers.where.not(rollback_of_id: nil).select(:rollback_of_id))
      landed.where(epic_id: nil).or(landed.where.not(epic_id: blockers.where.not(rollback_epic_id: nil).select(:rollback_epic_id)))
    end

    def add_moves(rows)
      # Configuration is repository-scoped. Read it once per fork, never once per Job.
      forks = Repository.where(id: @managed.select(:repository_id)).where.not(upstream_repository_id: nil)
      enabled = forks.filter_map do |repo|
        return if @context.cancelled?
        policy = DeliveryPolicy.for(repository: repo)
        repo.id if policy.ref_movement_action_enabled?("send_job_upstream") && policy.upstream_export_enabled?
      end
      return if enabled.empty?

      jobs = @managed.where(repository_id: enabled)
      exported = JobPrLink.where(role: JobPrLink::ROLE_UPSTREAM_EXPORT).where.not(pr_number: nil)
      exporting = Workflow.where(trigger_kind: "upstream_export", state: %w[queued running])
      rows["move"] = jobs.where.not(state: "closed").where.not(branch_name: [ nil, "" ])
        .where.not(id: exported.select(:job_id)).where.not(id: exporting.select(:job_id))
      @blocked["move"] = -> { @owner.upstream_status(jobs.first) }
    end
  end
end
