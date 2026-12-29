module WorkflowSourceSnapshots
  # RefPublisher probes the exact remote ref first. Only materialize objects
  # on a miss, in a disposable bare repo independent of the workflow holder.
  class RerunPublisher < RefPublisher
    Workspace = Data.define(:path)

    def self.ensure!(snapshot:, run:)
      unless snapshot.source_sha.match?(/\A[0-9a-f]{40}\z/) && snapshot.source_ref.start_with?("refs/syrus/")
        raise InfrastructureStateError, "Invalid snapshot identity"
      end

      Dir.mktmpdir("grader-source") do |path|
        new(run:, workspace: Workspace.new(path), source_sha: snapshot.source_sha,
          remote_ref: snapshot.source_ref, snapshot:).publish!
      end
    rescue ArgumentError, ActiveStorage::Error => error
      raise InfrastructureStateError, error.message
    end

    def initialize(snapshot:, **options)
      @snapshot = snapshot
      super(**options)
    end

    private

    def push_ref!
      path = workspace.path
      git.run("init", "--bare", chdir: path)
      if @snapshot.source_bundle.attached?
        @snapshot.source_bundle.open do |file|
          git.run("fetch", "--no-tags", file.path, "HEAD", chdir: path)
        end
      else
        authenticated_git("git_workflow_source_snapshot_fetch") do |url|
          git.run("fetch", "--no-tags", url, source_sha, chdir: path, env:)
        end
      end
      actual = git.run("rev-parse", "--verify", "FETCH_HEAD^{commit}", chdir: path).strip
      raise InfrastructureStateError, "Unexpected snapshot commit" unless actual == source_sha

      authenticated_git("git_workflow_source_snapshot_push") do |url|
        git.run("push", "--force-with-lease=#{remote_ref}:", url, "#{source_sha}:#{remote_ref}", chdir: path, env:)
      end
    end
  end
end
