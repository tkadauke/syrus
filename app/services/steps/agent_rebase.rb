module Steps
  # Second step of Rebase workflow. Agentic: spawns claude with
  # Prompts::Rebase to resolve the conflicts that AutoRebase
  # couldn't.
  #
  # Note: this handler ONLY runs when reached. AutoRebase cancels
  # this step on a clean rebase, so the dispatcher advances to
  # ForcePush in that case and we never get here.
  class AgentRebase < Base
    include PublicationStep

    def self.recovery_publication_role = :branch_head
    # The branch head the agent rewrote: force_push's protected head when
    # auto_rebase could not record one, so it never leases on an unclassified
    # live remote head.
    PRE_SHA_ARTIFACT = "agent_rebase_pre_sha".freeze

    def call
      workspace.setup
      refresh_base_ref!
      run.update!(prompt: compose_prompt) if run.prompt.blank?

      log("invoking agent for agent_rebase step (#{workflow.slug})")
      pre_sha = head_sha
      workflow.set_artifact!(PRE_SHA_ARTIFACT, pre_sha) if pre_sha.present?
      run_agent(prompt: run.prompt)

      post_sha = head_sha
      if pre_sha == post_sha
        fail_with!(:rebase_no_progress, "agent_rebase: agent didn't move HEAD (rebase aborted or no-op)",
                   evidence: { head_sha: post_sha })
      end

      log("agent_rebase: rebased #{pre_sha[0, 7]} → #{post_sha[0, 7]}")
      run.update!(head_sha: post_sha)
      # The rebased head exists only in this workspace until pushed; publish a
      # durable ref so the workspace can be pruned once the work is landed.
      publish_run_checkpoint!
    end

    private

    # The agent rebases onto origin/<base> but cannot fetch it: agents get no
    # GitHub credentials, so on a private repository an unauthenticated fetch
    # fails. auto_rebase worked in a throwaway clone, so this workspace's ref is
    # only as fresh as the workspace. Fetch it here with Syrus's credentials;
    # the prompt tells the agent the ref is current and not to fetch.
    def refresh_base_ref!
      base = RebaseTarget.branch_for(job: job, workflow: workflow)
      return if base.blank?

      git = streaming_git(env: { "GIT_TERMINAL_PROMPT" => "0" })
      GithubAuthenticatedGit.run(repository: repository, user: job.user, git: git, operation_type: "git_agent_rebase_fetch", log: method(:log)) do |url|
        git.run("fetch", url, "+refs/heads/#{base}:refs/remotes/origin/#{base}", chdir: workspace.path.to_s)
      end
    end

    def compose_prompt
      pr_number = job.pr_number || job.external_pr_number
      Prompts::Rebase.new(
        repo_slug: repository.slug,
        branch_name: RebaseTarget.source_branch_for(job: job, workflow: workflow),
        base_branch: RebaseTarget.branch_for(job: job, workflow: workflow),
        pr_number: pr_number,
        old_base_sha: workflow.artifact("detach_job")&.dig("owned_patch_base_sha")
      ).to_s
    end
  end
end
