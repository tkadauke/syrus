module BreakGlass
  class Workspace
    class Unavailable < StandardError
      attr_reader :declared_problem

      def initialize(reason, workflow_id)
        @declared_problem = FailureProblems.declare(:workspace_checkout_invalid, { reason:, workflow_id: })
        super("Break-glass workspace unavailable (#{reason})")
      end
    end

    def initialize(workflow, destination)
      @workflow = workflow
      @destination = destination
      @source_id = workflow.artifact("failed_workflow_id")
    end

    # Stage beside the destination. Neither a partial copy nor an unverified
    # fetch may be reused by a later setup after a crash.
    def prepare!
      if @workflow.artifact("break_glass_workspace")
        secure_checkout!(@destination)
        return
      end
      refuse!(:unexpected_destination) if @destination.exist? || @destination.symlink?
      source = @workflow.job.workflows.failed.find_by(id: @source_id)
      refuse!(:invalid_source) unless source

      Dir.mktmpdir("repair-", @destination.dirname.to_s) do |dir|
        staged = Pathname(dir).join("checkout")
        evidence = snapshot(source, staged) || retry_from_source(source) { |ref| yield staged, ref }
        secure_checkout!(staged)
        staged.rename(@destination)
        @workflow.set_artifact!("break_glass_workspace", evidence)
        WorkflowWorkspaceLifecycle.created!(@workflow)
      end
    end

    private

    # An earlier agent can leave hooks, URL rewrites, includes or a different
    # common Git directory behind. Rebuild local configuration before the
    # first Git command of every step, including publication retries.
    def secure_checkout!(root)
      git = root.join(".git")
      info = git.join("info")
      exclude = info.join("exclude")
      refuse!(:invalid_checkout) unless [ root, git, info ].all? { |dir| dir.lstat.directory? }
      refuse!(:invalid_checkout) if git.join("commondir").symlink? || git.join("commondir").exist?
      refuse!(:invalid_checkout) if exclude.symlink? || (exclude.exist? && (!exclude.file? || exclude.lstat.nlink != 1))

      Tempfile.create("repair-config", git) do |config|
        config.write(<<~CONFIG)
          [core]
            hooksPath = /dev/null
            bare = false
          [remote "origin"]
            url = #{@workflow.job.repository.remote_url.to_json}
            fetch = +refs/heads/*:refs/remotes/origin/*
        CONFIG
        config.close
        File.rename(config.path, git.join("config"))
      end
    rescue SystemCallError => error
      refuse!(error.class.name)
    end

    def snapshot(source, staged)
      return if source.cleaned_up_at
      storage = source.last_workspace_storage_key.presence
      return unless storage ? storage == WorkerStorageIdentity.queue_key : source.last_workspace_hostname == SyrusVersion.hostname

      path = WorkflowWorkspace.path_for(source)
      lock_path = WorkflowWorkspace.lock_path_for(source)
      FileUtils.mkdir_p(lock_path.dirname)
      File.open(lock_path, File::CREAT | File::RDWR) do |lock|
        refuse!(:source_busy) unless lock.flock(File::LOCK_EX | File::LOCK_NB)
        return unless path.exist?
        refuse!(:invalid_checkout) if path.symlink? || path.join(".git").symlink? || !path.join(".git").directory?

        # Copy the index and Git operation state as well as tracked, untracked
        # and ignored files. A local clone would only preserve commits.
        FileUtils.cp_r(path, staged, preserve: true, dereference_root: false)
        { "mode" => "snapshot", "failed_workflow_id" => source.id }
      end
    rescue SystemCallError => error
      refuse!(error.class.name)
    end

    def retry_from_source(source)
      recovery = WorkflowWorkspaceRecovery.new(workflow: source)
      recorded_head = source.job.mergeability_head_sha.presence || source.job.pr_checks_sha.presence
      point = recovery.durable_candidates.select do |candidate|
        candidate.source.in?(%w[source_snapshot run_checkpoint]) ||
          (candidate.source == "durable_branch" && candidate.sha == recorded_head)
      end.max_by { |candidate| [ candidate.published_at, candidate.id ] }
      refuse!(:no_durable_source) unless point
      refuse!(:source_changed) unless yield(point.ref) == point.sha

      { "mode" => "retry_from_source", "failed_workflow_id" => source.id,
        "source" => point.source, "ref" => point.ref, "sha" => point.sha }
    end

    def refuse!(reason)
      raise Unavailable.new(reason, @source_id)
    end
  end
end
