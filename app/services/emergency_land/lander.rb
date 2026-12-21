module EmergencyLand
  # Lands an eligible Job's already-pushed branch immediately, bypassing
  # Syrus's own grader/adversarial-review/visual-review pipeline. Opens the
  # PR the normal way (PullRequestOpener) if one doesn't exist yet for the
  # recorded Job branch, then merges it through GitHub's merge API the
  # same way Steps::AutoMerge does. Never pushes directly to the default
  # branch and never runs a grader or review step -- it only skips Syrus's
  # own gates, not GitHub's (a real merge conflict still refuses).
  #
  # Intentionally has no pending-action/confirmation or MCP-tool wiring of
  # its own -- this is the backend capability an operator-confirmed pending
  # action calls into; that wiring is a separate Job.
  class Lander
    class MergeCompletedError < StandardError; end

    class PullRequestCreationRetriesExhausted < StandardError
      attr_reader :attempts, :last_error

      def initialize(attempts:, last_error:)
        @attempts = attempts
        @last_error = last_error
        super("Emergency-land PR creation failed after #{attempts} attempts: #{last_error.class}: #{last_error.message}")
      end
    end

    Result = Data.define(:status, :message, :job, :pr_number) do
      def success?
        status == :success
      end

      def refused?
        status == :refused
      end

      def failure?
        status == :failure
      end
    end

    FEATURE_DISABLED_MESSAGE = "Emergency land is not enabled on this instance.".freeze
    PERMISSION_DENIED_MESSAGE = "Emergency land requires repository admin permissions.".freeze
    ELIGIBLE_STATES = %w[queued implemented approved failed coding].freeze
    SKIPPED_CONTROLS = %w[graders adversarial_review security_review visual_review admission_control normal_worker_queue].freeze
    MERGEABILITY_POLL_INTERVAL = 2.seconds
    MERGEABILITY_WAIT_CEILING = 30.seconds
    PR_CREATE_MAX_ATTEMPTS = 4
    PR_CREATE_INITIAL_DELAY = 1.second
    PR_CREATE_MAX_DELAY = 8.seconds
    TRANSIENT_PR_CREATE_STATUSES = [ 500, 502, 503, 504 ].freeze

    def self.eligible_state?(job) = job.state.in?(ELIGIBLE_STATES)

    def self.land(job:, user:, expected_sha: nil, client: nil, mergeability_poll_interval: MERGEABILITY_POLL_INTERVAL,
      mergeability_wait_ceiling: MERGEABILITY_WAIT_CEILING, sleeper: Kernel.method(:sleep),
      pr_create_max_attempts: PR_CREATE_MAX_ATTEMPTS, pr_create_initial_delay: PR_CREATE_INITIAL_DELAY,
      pr_create_max_delay: PR_CREATE_MAX_DELAY, retry_randomizer: Random.method(:rand))
      new(job: job, user: user, expected_sha: expected_sha, client: client, mergeability_poll_interval: mergeability_poll_interval,
        mergeability_wait_ceiling: mergeability_wait_ceiling, sleeper: sleeper,
        pr_create_max_attempts: pr_create_max_attempts, pr_create_initial_delay: pr_create_initial_delay,
        pr_create_max_delay: pr_create_max_delay, retry_randomizer: retry_randomizer).land
    end

    def initialize(job:, user:, expected_sha: nil, client: nil, mergeability_poll_interval: MERGEABILITY_POLL_INTERVAL,
      mergeability_wait_ceiling: MERGEABILITY_WAIT_CEILING, sleeper: Kernel.method(:sleep),
      pr_create_max_attempts: PR_CREATE_MAX_ATTEMPTS, pr_create_initial_delay: PR_CREATE_INITIAL_DELAY,
      pr_create_max_delay: PR_CREATE_MAX_DELAY, retry_randomizer: Random.method(:rand))
      @job = job
      @user = user
      @repository = job.repository
      @client = client
      @expected_sha = expected_sha.to_s.presence
      @mergeability_poll_interval = mergeability_poll_interval
      @mergeability_wait_ceiling = mergeability_wait_ceiling
      @sleeper = sleeper
      @pr_create_max_attempts = pr_create_max_attempts
      @pr_create_initial_delay = pr_create_initial_delay
      @pr_create_max_delay = pr_create_max_delay
      @retry_randomizer = retry_randomizer
    end

    def land
      return refuse(FEATURE_DISABLED_MESSAGE) unless Feature.emergency_land_enabled?
      return refuse(PERMISSION_DENIED_MESSAGE) unless Permission.granted?(user: user, repository: repository)
      return refuse("#{job.slug} is not in an emergency-land eligible state (current: #{job.state}).") unless self.class.eligible_state?(job)
      return refuse("#{job.slug} has active runtime work; cancel or finish it before emergency landing.") unless runtime_retirable?
      return refuse("#{job.slug} has unsatisfied dependencies.") unless job.dependencies_satisfied?
      return refuse("Branch #{job.branch_name} belongs to more than one open Job; select an unambiguous branch.") if ambiguous_branch?
      return refuse(no_commits_message) unless commits_ahead_of_default_branch?

      pr_number = open_pull_request!
      pull_request = validated_pull_request(pr_number)
      return refuse(pr_identity_mismatch_message(pr_number, pull_request)) unless pull_request_matches_job?(pull_request)
      pull_request = wait_for_mergeability(pr_number, pull_request)
      return refuse(pr_identity_mismatch_message(pr_number, pull_request)) unless pull_request_matches_job?(pull_request)
      return refuse(not_mergeable_message(pr_number)) if pull_request.mergeable == false
      return refuse(mergeability_unknown_message(pr_number)) if pull_request.mergeable.nil?
      current_sha = pr_head_sha(pull_request)
      return failure("GitHub did not report a head SHA for PR ##{pr_number}.") if current_sha.blank?
      confirmed_sha = expected_sha || current_sha
      return refuse(head_moved_message(current_sha)) unless current_sha == confirmed_sha

      runtime_retired = job.with_lock do
        next false unless runtime_retirable?

        retire_zero_run_handoffs!
        true
      end
      return refuse("#{job.slug} acquired active runtime work while emergency land was validating; retry after it finishes.") unless runtime_retired

      merge = with_merge_lock { merge!(pr_number, expected_sha: confirmed_sha) }
      return refuse(merge_lock_busy_message) if merge == :merge_lock_busy
      return failure("GitHub did not report PR ##{pr_number} as merged.") unless merged?(merge)

      begin
        record_audit!(pr_number: pr_number, merge: merge, source_sha: confirmed_sha)
        success(pr_number)
      rescue StandardError => e
        raise MergeCompletedError, "PR ##{pr_number} merged, but recording its emergency-land result failed: #{e.class}: #{e.message}"
      end
    rescue WorkUnits::Launcher::LockConflict => e
      refuse("#{job.slug} acquired active work (#{e.work_unit&.slug || e.lock_key}) while emergency land was validating; retry after it finishes.")
    rescue PullRequestCreationRetriesExhausted => e
      failure("GitHub failed to create the emergency-land pull request after #{e.attempts} attempts " \
        "(#{e.last_error.class}: #{e.last_error.message}). The Job and branch are still available; retry emergency land later.")
    rescue Octokit::Error => e
      failure("GitHub error: #{e.class}: #{e.message}")
    rescue RepositoryContent::Error => e
      failure("Repository content error: #{e.class}: #{e.message}")
    end

    private

    attr_reader :job, :user, :repository, :expected_sha

    def runtime_retirable?
      return false if job.any_active_run?

      WorkUnits::Ownership.active_units_for_job(job).all? do |unit|
        workflow = unit.workflow
        !unit.running? && !workflow&.runs&.exists?
      end
    end

    def retire_zero_run_handoffs!
      WorkUnits::Ownership.active_units_for_job(job).each do |unit|
        workflow = unit.workflow
        if workflow&.queued?
          WorkUnits::WorkflowCancellation.cancel!(workflow, reason: "emergency_land_superseded",
            artifacts: { "cancelled_reason" => "emergency_land_superseded", "cancelled_at" => Time.current.iso8601 })
        end
        unit.preempt!(reason: "emergency_land_superseded") if unit.active?
      end
    end

    def ambiguous_branch?
      return false if job.branch_name.blank?

      repository.jobs.where(branch_name: job.branch_name).where.not(id: job.id).where.not(state: "closed").exists?
    end

    def commits_ahead_of_default_branch?
      return false if job.branch_name.blank?

      content = RepositoryContent.for(repository, user: job.user)
      base = content.resolve(repository.default_branch, max_age: 0)
      head = content.resolve(job.branch_name, max_age: 0)
      content.history(base: base, head: head).commits.present?
    rescue RepositoryContent::UnknownRevision
      false
    end

    def no_commits_message
      branch_label = job.branch_name.presence || "the coding-mode branch"
      "#{branch_label} has no pushed commits ahead of #{repository.default_branch}."
    end

    def open_pull_request!
      return job.pr_number if job.pr_number.present?

      attempts = 0
      begin
        attempts += 1
        pr_number = PullRequestOpener.new(repository, client: client).open(
          branch: job.branch_name,
          title: job.title,
          body: pr_body,
          job: job
        )
      rescue Octokit::Error => e
        raise unless transient_pr_create_error?(e)
        raise PullRequestCreationRetriesExhausted.new(attempts: attempts, last_error: e) if attempts >= @pr_create_max_attempts

        @sleeper.call(pr_create_retry_delay(attempts))
        retry
      end
      job.update!(pr_number: pr_number)
      pr_number
    end

    def transient_pr_create_error?(error)
      error.respond_to?(:response_status) && error.response_status.to_i.in?(TRANSIENT_PR_CREATE_STATUSES)
    end

    def pr_create_retry_delay(failed_attempts)
      exponential_delay = @pr_create_initial_delay * (2**(failed_attempts - 1))
      jittered_delay = exponential_delay * (0.5 + @retry_randomizer.call)
      [ jittered_delay, @pr_create_max_delay ].min
    end

    def pr_body
      job.issue_body.presence || "Emergency landed via Syrus."
    end

    def validated_pull_request(pr_number)
      client.pull_request(repository.slug, pr_number, bypass_cache: true)
    end

    def pull_request_matches_job?(pull_request)
      pull_request&.head&.ref.to_s == job.branch_name.to_s &&
        pull_request&.head&.repo&.full_name.to_s.casecmp?(repository.slug) &&
        pull_request&.base&.ref.to_s == job.effective_base_branch.to_s
    end

    def pr_identity_mismatch_message(pr_number, pull_request)
      actual_head_repo = pull_request&.head&.repo&.full_name.to_s.presence || "unknown repository"
      actual_head_ref = pull_request&.head&.ref.to_s.presence || "unknown branch"
      actual_base_ref = pull_request&.base&.ref.to_s.presence || "unknown base"
      "PR ##{pr_number} targets #{actual_base_ref} from #{actual_head_repo}:#{actual_head_ref}; expected " \
        "#{job.effective_base_branch} from #{repository.slug}:#{job.branch_name}."
    end

    def wait_for_mergeability(pr_number, pull_request)
      remaining = @mergeability_wait_ceiling
      while pull_request.mergeable.nil? && remaining >= @mergeability_poll_interval && @mergeability_poll_interval.positive?
        @sleeper.call(@mergeability_poll_interval)
        remaining -= @mergeability_poll_interval
        pull_request = validated_pull_request(pr_number)
        break unless pull_request_matches_job?(pull_request)
      end
      pull_request
    end

    def not_mergeable_message(pr_number)
      "GitHub reports PR ##{pr_number} is not mergeable."
    end

    def mergeability_unknown_message(pr_number)
      "GitHub has not finished computing mergeability for PR ##{pr_number}; retry emergency land shortly."
    end

    def pr_head_sha(pull_request)
      pull_request&.head&.sha.to_s.presence
    end

    def head_moved_message(current_sha)
      "The confirmed head moved from #{expected_sha} to #{current_sha}; request a new emergency-land confirmation."
    end

    def merge!(pr_number, expected_sha:)
      PullRequestMerger.new(repository, client: client).merge(
        pr_number: pr_number,
        commit_title: "Merge #{repository.slug}##{pr_number} via Syrus (emergency land)",
        expected_sha: expected_sha
      )
    end

    # NY43: the per-branch merge lock, held on a short-lived emergency_land
    # WorkUnit for the merge call, so a landing lane cannot merge between its
    # head check and this merge (formal/SyrusModel/MergeExclusion.lean). Waits
    # as long as a landing step would, then refuses; the operator retries.
    def with_merge_lock
      key = WorkDefinitions.merge_lock_key_for(job)
      return yield if key.nil?

      unit = launch_merge_lock_unit!
      outcome = "cancelled"
      merge_completed = false
      return :merge_lock_busy unless acquire_merge_lock(unit, key)

      outcome = "failed"
      result = yield
      merge_completed = merged?(result)
      outcome = "succeeded" if merge_completed
      result
    ensure
      begin
        unit&.mark_terminal!(outcome) if unit && !unit.reload.terminal?
      rescue StandardError => e
        raise MergeCompletedError,
          "GitHub completed the emergency-land merge, but releasing its merge lock failed: #{e.class}: #{e.message}" if merge_completed

        raise
      end
    end

    def launch_merge_lock_unit!
      WorkUnits::Launcher.start_workflowless!(kind: "emergency_land", job: job, source_type: "emergency_land")
    end

    def acquire_merge_lock(unit, key)
      deadline = Time.current + Steps::MergeLockControl.merge_lock_wait
      loop do
        begin
          return unit.work_unit_locks.create!(lock_key: key) unless WorkUnitLock.active.exists?(lock_key: key)
        rescue ActiveRecord::RecordNotUnique
          nil
        end
        return nil if Time.current >= deadline

        poll = Steps::MergeLockControl.merge_lock_poll.to_f
        @sleeper.call(poll) if poll.positive?
      end
    end

    def merge_lock_busy_message
      "A landing lane holds the merge lock for #{job.effective_base_branch}; retry emergency land when it finishes."
    end

    def merged?(merge)
      merge.respond_to?(:merged) ? merge.merged : merge[:merged]
    end

    def merge_sha(merge)
      merge.respond_to?(:sha) ? merge.sha : merge[:sha]
    end

    def record_audit!(pr_number:, merge:, source_sha:)
      attrs = {
        pr_number: pr_number,
        closure_reason: "emergency_landed",
        emergency_landed_at: Time.current,
        emergency_landed_by_user_id: user.id,
        emergency_landed_by_membership_tier: confirmer_tier,
        emergency_land_source_sha: source_sha,
        emergency_land_skipped_controls: SKIPPED_CONTROLS
      }
      sha = merge_sha(merge)
      attrs[:landed_sha] = sha if sha.present?
      job.update!(attrs)
      job.close! if job.may_close?
    end

    # Repository membership tier the confirming user held at confirmation
    # time -- kept alongside closure_reason so the audit trail is queryable
    # without re-deriving permission state from current, possibly-changed
    # RepositoryMembership rows.
    def confirmer_tier
      return "global_admin" if user.admin?

      repository.effective_role_for(user)
    end

    def client
      @client ||= GithubClient.for_authorship(repository: repository, job: job)
    end

    def refuse(message)
      Result.new(status: :refused, message: message, job: job, pr_number: nil)
    end

    def failure(message)
      Result.new(status: :failure, message: message, job: job, pr_number: nil)
    end

    def success(pr_number)
      Result.new(status: :success, message: "Merged PR ##{pr_number} via emergency land.", job: job, pr_number: pr_number)
    end
  end
end
