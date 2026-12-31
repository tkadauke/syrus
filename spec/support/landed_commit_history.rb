# Exercise the backfill and its failure classification with local Git history
# and GitHub responses controlled by the example.
module LandedCommitHistory
  def stub_landing_history(repository, commits: 1, git_log: "landed-sha", status: 200)
    unless @landing_logs
      logs = @landing_logs = {}
      allow_any_instance_of(RepositoryBareClone).to receive(:sync!).and_wrap_original do |sync, **args|
        logs.key?(sync.receiver.path.to_s) || sync.call(**args)
      end
      allow_any_instance_of(GitRunner).to receive(:run).and_wrap_original do |run, *args, **options|
        directory = options[:chdir].to_s
        next run.call(*args, **options) unless args.first == "log" && logs.key?(directory)

        result = logs.fetch(directory)
        raise result if result.is_a?(Exception)

        result
      end
    end
    @landing_logs[RepositoryBareClone.path_for(repository).to_s] = git_log
    path = "https://api.github.com/repos/#{repository.slug}/pulls"
    stub_request(:get, %r{\A#{Regexp.escape(path)}/\d+/commits(?:\?.*)?\z})
      .to_return_json(status:, body: status == 200 ? Array.new(commits) { |i| { sha: "commit-#{i}" } } : { message: "pull request was deleted" })
  end
end
