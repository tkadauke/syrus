module Steps
  # Shared helpers for the Epic merge-train steps. The MergeTrain row is
  # created by the dispatcher (LandingQueueProcessor) and referenced from
  # the Workflow's artifacts under "merge_train_id".
  module MergeTrainStep
    def self.included(handler)
      handler.include(MergeTrainUnit)
    end

    # Why a train has to be rebuilt, as a closed set. The code says that the
    # train must be rebuilt; this says which precondition of the train failed,
    # so nothing downstream has to read the message to tell them apart.
    REBUILD_REASONS = %w[
      train_terminal
      integration_branch_missing
      integration_branch_unavailable
      integration_checkout_foreign
      integration_head_foreign
      members_not_landing
      epic_dependencies_incomplete
      base_moved
      built_base_unknown
      moved_base_unknown
    ].freeze

    private

    # Fails the step with merge_train_rebuild_required and a typed reason.
    def rebuild_required!(reason, message, evidence: {})
      reason = reason.to_s
      raise ArgumentError, "unknown merge train rebuild reason #{reason.inspect}" unless REBUILD_REASONS.include?(reason)

      fail_with!(:merge_train_rebuild_required, message, evidence: evidence.merge(rebuild_reason: reason))
    end

    def merge_train
      @merge_train ||= begin
        id = workflow.artifact("merge_train_id")
        raise Base::StepFailed, "merge_train: workflow has no merge_train_id artifact" if id.blank?

        train = MergeTrain.find_by(id: id) ||
          raise(Base::StepFailed, "merge_train: MergeTrain ##{id} not found")
        if train.terminal?
          rebuild_required!(:train_terminal, "merge_train: MergeTrain ##{id} is #{train.state}; rebuild required",
                            evidence: { merge_train_id: id, state: train.state })
        end

        train
      end
    end

    def epic
      merge_train.epic
    end

    def checkout_integration_branch!(git, train, chdir:, context:)
      if train.integration_branch.blank?
        rebuild_required!(:integration_branch_missing, "#{context}: integration branch is missing; rebuild required",
                          evidence: { context: context, merge_train_id: train.id })
      end

      if train.integration_sha.present?
        git.run("checkout", "-B", train.integration_branch, train.integration_sha, chdir: chdir)
      else
        git.run("checkout", train.integration_branch, chdir: chdir)
      end
    rescue GitRunner::GitError => e
      rebuild_required!(:integration_branch_unavailable,
                        "#{context}: built integration branch #{train.integration_branch} " \
                        "at #{train.integration_sha.presence || 'unknown SHA'} is unavailable; rebuild required (#{e.message})",
                        evidence: { context: context, integration_branch: train.integration_branch,
                                    integration_sha: train.integration_sha })
    end

    def current_git_branch(git, chdir)
      git.run("rev-parse", "--abbrev-ref", "HEAD", chdir: chdir).to_s.strip
    rescue GitRunner::GitError
      nil
    end

    def local_branch_sha(git, branch, chdir)
      git.run("rev-parse", "--verify", "refs/heads/#{branch}", chdir: chdir).to_s.strip.presence
    rescue GitRunner::GitError
      nil
    end

    def ensure_integration_branch_ref_at_head!(git, train, chdir:, context:)
      branch = train.integration_branch.to_s
      if branch.blank?
        rebuild_required!(:integration_branch_missing, "#{context}: integration branch is missing; rebuild required",
                          evidence: { context: context, merge_train_id: train.id })
      end

      head_sha = git.run("rev-parse", "HEAD", chdir: chdir).to_s.strip
      branch_sha = local_branch_sha(git, branch, chdir)
      return head_sha if branch_sha == head_sha

      current_branch = current_git_branch(git, chdir)
      if current_branch == branch || current_branch == "HEAD"
        git.run("checkout", "-B", branch, head_sha, chdir: chdir)
        return head_sha
      end

      rebuild_required!(:integration_checkout_foreign,
                        "#{context}: checkout is on #{current_branch.presence || 'unknown branch'}, " \
                        "not integration branch #{branch}; rebuild required",
                        evidence: { context: context, current_branch: current_branch, integration_branch: branch })
    rescue GitRunner::GitError => e
      raise Base::StepFailed,
            "#{context}: could not update integration branch #{train.integration_branch}: #{e.message}"
    end

    def publish_integration_head!(git, train, chdir:, context:, operation_type:)
      branch = train.integration_branch.to_s
      head_sha = ensure_integration_branch_ref_at_head!(git, train, chdir: chdir, context: context)

      GithubAuthenticatedGit.run(repository: repository, user: job.user, git: git, operation_type: operation_type, log: method(:log)) do |url|
        lease_args = integration_push_lease_args(git, chdir, branch, url, train: train, context: context)
        git.run("push", *lease_args, url, "HEAD:refs/heads/#{branch}", chdir: chdir)
      end
      git.run("update-ref", "refs/remotes/origin/#{branch}", head_sha, chdir: chdir)
      workflow.set_artifact!(WorkflowWorkspace::REQUIRED_BRANCH_ARTIFACT, branch)
      head_sha
    end

    # The integration branch is Syrus's alone, so the heads it may be
    # overwritten from are the train's recorded head and any head Syrus
    # published to it. Any other remote head is classified with BranchTruth
    # first: only a head this publication already contains (or equals) is
    # replaced; one carrying work the train never built is neither overwritten
    # nor adopted into the train's evidence -- the train is rebuilt.
    def integration_push_lease_args(git, chdir, branch, push_url, train: nil, context: "merge_train")
      expected = remote_integration_branch_sha(git, chdir, branch, push_url)
      return [] if expected.blank?
      return [ "--force-with-lease=refs/heads/#{branch}:#{expected}" ] if protected_integration_head?(train, branch, expected)

      git.run("fetch", push_url, "+refs/heads/#{branch}:refs/remotes/origin/#{branch}", chdir: chdir)
      truth = BranchTruth.classify(git: git, chdir: chdir, local: "HEAD", remote: expected)
      log("#{context}: integration branch #{branch} remote=#{expected.first(9)} is #{truth.relation} -> #{truth.outcome}", kind: "system")
      return [ "--force-with-lease=refs/heads/#{branch}:#{expected}" ] if truth.publish? || truth.up_to_date?

      rebuild_required!(:integration_head_foreign,
                        "#{context}: integration branch #{branch} holds #{expected.first(9)}, which neither the train recorded " \
                        "nor Syrus published, and which carries work this publication lacks (#{truth.relation}); rebuild required",
                        evidence: truth.to_h.symbolize_keys.merge(context: context, integration_branch: branch,
                                                                  integration_sha: train&.integration_sha))
    end

    def protected_integration_head?(train, branch, sha)
      sha == train&.integration_sha.presence || BranchPublication.published?(branch_name: branch, sha: sha)
    end

    def remote_integration_branch_sha(git, chdir, branch, push_url)
      output = git.run("ls-remote", "--heads", push_url, "refs/heads/#{branch}", chdir: chdir)
      GitRunner.remote_ref_sha(output, "refs/heads/#{branch}")
    rescue GitRunner::GitError => e
      log("#{branch}: could not read remote integration branch tip (#{e.message.to_s.lines.first.to_s.strip}); pushing without a lease",
          kind: "system")
      nil
    end

    # LandedCommit attribution target for train-level (not per-member)
    # commits: the Epic for an Epic-backed train, the MergeTrain itself for a
    # bundle-backed train (there's no Epic to attach to). nil is unreachable
    # in practice -- MergeTrain validates it is always exactly one of the two.
    def landed_commit_landable(train)
      return train.epic if train.epic_backed?
      return train if train.bundle_backed?

      nil
    end
  end
end
