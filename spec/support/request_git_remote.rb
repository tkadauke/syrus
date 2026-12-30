require "tmpdir"

module RequestGitRemote
  def with_local_git
    previous = ENV["SYRUS_DATA_ROOT"]
    Dir.mktmpdir("request-git") do |dir|
      ENV["SYRUS_DATA_ROOT"] = dir
      yield
    end
  ensure
    ENV["SYRUS_DATA_ROOT"] = previous
  end

  def create_remote(repository, branches: [], config: nil, remote_operations: [])
    remote = File.join(ENV.fetch("SYRUS_DATA_ROOT"), "remote")
    git = GitRunner.new
    git.run("init", "-b", repository.default_branch, remote)
    if config
      File.write(File.join(remote, ".syrus.yml"), config)
      git.run("add", ".syrus.yml", chdir: remote)
    end
    git.run("-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "--allow-empty", "-m", "Initial", chdir: remote)
    branches.each { |branch| git.run("branch", branch, chdir: remote) }
    # The subprocess environment is isolated. Map the remote at the Git
    # command boundary so clones and fetches operate on local files.
    allow(GitRunner).to receive(:command).and_wrap_original do |command, args|
      if args.first.in?(%w[clone fetch])
        remote_operations << args.first
        args = args.map do |value|
          next value unless value.to_s.start_with?("https://")
          raise "Unexpected Git remote" unless value == repository.authenticated_push_url("ghp_test")

          remote
        end
      end
      command.call(args)
    end
    git.run("rev-parse", "HEAD", chdir: remote).strip
  end

  def with_landed_commit(job)
    with_local_git do
      job.user.update!(github_token: "ghp_test")
      remote_operations = []
      sha = create_remote(job.repository, remote_operations: remote_operations, config: "grade:\n  - name: smoke\n    run: bin/smoke\n    phases: [unland]\n")
      # TargetGraph reads a working tree. A bare clone alone has no
      # checked-out configuration for the unland grader selection.
      clone = RepositoryBareClone.new(job.repository)
      clone.sync!(user: job.user)
      File.write(clone.path.join(".syrus.yml"), clone.read_from_default_branch(".syrus.yml"))
      job.update!(landed_sha: sha)
      LandedCommit.create!(landable: job, sha: sha, kind: "implementation", position: 0)
      yield sha, remote_operations
    end
  end
end
