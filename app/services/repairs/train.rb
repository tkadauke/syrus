module Repairs
  # A repair owns exactly the source membership. Re-running the queue's
  # candidate selection here could silently substitute other approved Jobs.
  class Train
    attr_reader :train, :members, :ejected, :heads

    def self.latest(job)
      MergeTrain.where(id: MergeTrainMember.where(job_id: job.id).select(:merge_train_id)).order(id: :desc).first
    end

    def initialize(train, eject: nil, lock: false, preloaded: false)
      @train = train
      @members = if preloaded && !lock
        train.members.to_a
      else
        rows = train.members.preload(job: [ :repository, :user ])
        (lock ? rows.lock : rows).to_a
      end
      @ejected = members.find { |member| member.job_id == eject }
      @requested = eject
      @heads = members.to_h { |member| [ member.job_id, member.head_sha ] }
    end

    def identity
      members.map { |row| [ row.job_id, row.head_sha, row.job.pr_number, row.job.branch_name ] }
    end

    def artifacts
      { "rebuilt_from_train_id" => train.id, "ejected_job_ids" => excluded_ids }
    end

    def assembly
      @assembly ||= LandingBundleAssembler::Result.new(ready: true, reason: nil, priority: train.priority,
        members: (members - [ ejected ]).map(&:job))
    end

    def dispatcher
      if train.epic_backed?
        MergeTrainDispatcher.new(train.epic, bypass_cooldown: true, repair: self)
      else
        JobBundleDispatcher.new(train.repository, bypass_cooldown: true, repair: self)
      end
    end

    def conflict_id
      diagnostic = source_workflow&.runs&.where(state: "failed")&.reorder(id: :desc)&.first&.run_diagnostic
      diagnostic.problem_evidence.to_h["member_job_id"] if diagnostic&.problem_code == "merge_train_rebase_conflict"
    end

    def source_workflow
      return @source_workflow if defined?(@source_workflow)

      @source_workflow = Workflow.where(job_id: heads.keys, trigger_kind: "merge_train").where(created_at: train.created_at..).order(id: :desc)
        .detect { |workflow| workflow.artifact("merge_train_id").to_i == train.id }
    end

    def excluded_ids
      Array(source_workflow&.artifact("ejected_job_ids")) | Array(ejected&.job_id)
    end

    def authorized?(user)
      JobPolicy.manage_all_executions?(user, members.map(&:job))
    end

    def blocker
      return :train_superseded unless train.state == "failed" && latest?
      return :merge_train_in_progress if MergeTrain.active.exists?(repository_id: train.repository_id)
      return :active_work_lock if landing_locked? || WorkUnits::Ownership.active_job_ids(heads.keys).any?
      return :train_members_changed unless valid_membership?
      return :train_conflict_missing if @requested && (!ejected || conflict_id != @requested || !%w[approved implemented].include?(ejected.job.state))
      return :train_members_changed if assembly.members.empty? || !ordered?
      target = MergeTrains::LandingBranchResolver.call(repository: train.repository, members: assembly.members)
      return :train_members_changed unless target.ok? && target.base_branch == train.base_branch
      return :train_approval_missing unless assembly.members.all?(&:eligible_for_landing_dispatch?)
      return :train_approval_missing unless LandingApprovalGate.all_satisfied?(assembly.members, policy: DeliveryPolicy.for(repository: train.repository))
      return :train_head_changed unless members.all? { |member| recorded_head?(member) }
      return :merge_train_dispatch_blocked if dispatcher.blocker_reason

      nil
    end

    def verify!(user)
      refuse!(:not_applicable) unless authorized?(user)
      reason = blocker
      refuse!(reason) if reason
      members.each do |member|
        job = member.job
        client = GithubClient.for(repository: job.repository, user: job.user)
        pr = client.pull_request(job.repository.slug, job.pr_number, bypass_cache: true)
        refuse!(:train_head_changed) unless pr && MergeabilityRecorder.head_sha(pr) == member.head_sha
        refuse!(:train_not_mergeable) unless pr.state == "open" && (member == ejected || (pr.respond_to?(:mergeable) && pr.mergeable == true))
      end
      self
    rescue GithubCredentialsUnavailable, Octokit::Unauthorized
      refuse!(:train_credentials_unavailable)
    rescue Octokit::Error, Faraday::Error
      refuse!(:train_not_mergeable)
    end

    # A locking read sees commits made after the preview even under MySQL
    # repeatable read. The dispatcher holds the repository through reservation.
    def check_reservation!
      refuse!(:active_work_lock) if WorkUnitLock.landing_for(train.repository_id).lock.exists?
      refuse!(:merge_train_in_progress) if MergeTrain.active.where(repository_id: train.repository_id).lock.exists?
    end

    def refuse!(code)
      raise PendingActions::PreconditionMoot.new(I18n.t("repairs.availability.#{code}"), reason_code: code)
    end

    private

    def latest?
      scope = MergeTrain.where(repository_id: train.repository_id, epic_id: train.epic_id, priority: train.priority)
      !scope.where("id > ?", train.id).exists? &&
        !MergeTrainMember.where(job_id: heads.keys).where("merge_train_id > ?", train.id).exists?
    end

    def landing_locked?
      WorkUnitLock.landing_for(train.repository_id).exists? ||
        Job.where(repository_id: train.repository_id, state: "landing").exists?
    end

    def valid_membership?
      return false unless members.all? do |member|
        job = member.job
        %w[included failed].include?(member.state) && job.repository_id == train.repository_id &&
          job.epic_id == train.epic_id && job.pr_number.present? && !job.branch_deletion_claimed_at && !job.branch_deleted_at
      end
      if train.epic_backed?
        return !train.epic.work_jobs.where.not(state: "closed").where.not(id: heads.keys + excluded_ids).exists?
      end

      assembly.members.all? { |job| job.priority == train.priority && !job.external_pr? } &&
        assembly.members.map { |job| [ job.effective_owner_id, job.planned_execution_requirement.capabilities ] }.uniq.one?
    end

    # A subsequence is safe only if every open prerequisite is still earlier.
    def ordered?
      # At confirmation LandingRetrier holds every member Job lock.
      # Read the graph here so an edit that won the lock during preflight
      # is visible even when Rails cached the preview query.
      Job.uncached do
        ActiveRecord::Associations::Preloader.new(
          records: assembly.members,
          associations: [ :parent_job, { dependencies: [ :depends_on_epic, { depends_on_job: :deployment_stage_statuses } ] } ]
        ).call
      end
      earlier = Set.new
      retained = assembly.job_ids.to_set
      assembly.members.all? do |job|
        ready = (!job.parent_job_id || earlier.include?(job.parent_job_id) || job.parent_job&.closure_reason == "pr_merged") &&
          (job.dependencies_overridden_at || job.dependencies.all? do |dependency|
            id = dependency.depends_on_job_id
            earlier.include?(id) || (!retained.include?(id) && !excluded_ids.include?(id) &&
              !dependency.pending? && dependency.dependency_succeeded?)
          end)
        earlier << job.id
        ready
      end
    end

    def recorded_head?(member)
      current = member.job.mergeability_head_sha.presence || member.job.pr_checks_sha.presence
      member.head_sha.present? && (current.blank? || current == member.head_sha)
    end
  end
end
