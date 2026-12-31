require "rails_helper"

RSpec.describe App::TargetGraphCheckout do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  it "fetches explicit remote refs before exporting them" do
    ref = "refs/syrus/checkpoints/runs/123"
    Dir.mktmpdir do |dir|
      remote = File.join(dir, "remote")
      git = GitRunner.new
      git.run("init", "-b", "main", remote)
      git.run("-C", remote, "-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "--allow-empty", "-m", "main")
      File.write(File.join(remote, ".syrus.yml"), "prepare: []\n")
      git.run("-C", remote, "add", ".syrus.yml")
      git.run("-C", remote, "-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-m", "checkpoint")
      revision = git.run("-C", remote, "rev-parse", "HEAD").strip
      git.run("-C", remote, "update-ref", ref, revision)
      git.run("-C", remote, "update-ref", "refs/heads/main", "HEAD^")

      allow(WorkflowWorkspace).to receive(:data_root).and_return(Pathname.new(dir))
      allow(GithubAuthenticatedGit).to receive(:run).and_call_original
      allow(GithubAuthenticatedGit).to receive(:run).with(hash_including(repository: repository)).and_yield(remote)

      result = described_class.with_ref(repository: repository, user: user, ref: ref) do |path, sha|
        [ sha, path.join(".syrus.yml").read ]
      end
      expect(result).to eq([ revision, "prepare: []\n" ])
    end
  end
end
