require "rails_helper"
require "ostruct"
require "tmpdir"

# Conformance for formal/SyrusModel/ForcePushLease.lean. The fixture exhausts
# the integration publication decision's Boolean domain; the examples below
# call the real Ruby helper, its publish wrapper, and the real-git ref-update
# implementation rather than comparing hand-written argument builders.
RSpec.describe "ForcePushLease model conformance" do
  cases = FormalConformance.cases("force_push_lease")

  it "covers every integration observation and authorization combination" do
    expect(cases.map { |c| c.values_at("read_succeeded", "remote_present", "known_head") })
      .to match_array([ true, false ].repeated_permutation(3).to_a)
  end

  cases.each do |example|
    read_succeeded, remote_present, known_head, fails, leased = example.values_at(
      "read_succeeded", "remote_present", "known_head", "fails", "force_with_lease"
    )

    it "matches integration publication for read=#{read_succeeded}, present=#{remote_present}, known=#{known_head}" do
      handler = Steps::MergeTrainBuild.allocate
      git = instance_double(GitRunner)
      branch = "syrus/integration"
      tip = "a" * 40
      train = OpenStruct.new(integration_sha: known_head ? tip : nil, integration_branch: branch)
      allow(handler).to receive(:log)
      allow(BranchPublication).to receive(:published?).and_return(false)
      allow(BranchTruth).to receive(:classify).and_return(
        BranchTruth::Result.new(relation: :diverged, outcome: :ambiguous, local_sha: "local", remote_sha: tip,
                                base_sha: nil, local_fresh: nil, remote_fresh: nil, evidence: {})
      )
      allow(git).to receive(:run)
        .with("fetch", "push-url", "+refs/heads/#{branch}:refs/remotes/origin/#{branch}", chdir: "/tmp")
      if read_succeeded
        output = remote_present ? "#{tip}\trefs/heads/#{branch}\n" : ""
        allow(git).to receive(:run).with("ls-remote", "--heads", "push-url", "refs/heads/#{branch}", chdir: "/tmp").and_return(output)
      else
        allow(git).to receive(:run).with("ls-remote", "--heads", "push-url", "refs/heads/#{branch}", chdir: "/tmp")
          .and_raise(GitRunner::GitError.new([ "ls-remote" ], 128, "transport failed"))
      end

      invocation = -> { handler.send(:integration_push_lease_args, git, "/tmp", branch, "push-url", train:, context: "conformance") }
      if fails
        expect(&invocation).to raise_error(Steps::Base::StepFailed) do |error|
          expect(error.problem.code.to_s).to eq("merge_train_rebuild_required")
          expect(error.evidence).to include(rebuild_reason: "integration_head_foreign")
        end
      else
        expected = leased ? [ "--force-with-lease=refs/heads/#{branch}:#{tip}" ] : []
        expect(invocation.call).to eq(expected)
      end
    end
  end

  it "makes the integration publish wrapper use the lease decision" do
    handler = Steps::MergeTrainBuild.allocate
    git = instance_double(GitRunner)
    workflow = instance_double(Workflow, set_artifact!: nil)
    handler.instance_variable_set(:@git, git)
    handler.instance_variable_set(:@chdir, "/tmp")
    handler.instance_variable_set(:@integration, "syrus/integration")
    allow(handler).to receive_messages(repository: double, job: OpenStruct.new(user: double), merge_train: double, workflow:, log: nil)
    allow(handler).to receive(:integration_push_lease_args).and_return([ "--force-with-lease=refs/heads/syrus/integration:old" ])
    allow(GithubAuthenticatedGit).to receive(:run).and_yield("push-url")
    allow(git).to receive(:run)

    handler.send(:publish_integration_branch!, "new")

    expect(git).to have_received(:run).with(
      "push", "--force-with-lease=refs/heads/syrus/integration:old", "push-url",
      "syrus/integration:refs/heads/syrus/integration", chdir: "/tmp"
    )
  end

  it "makes the ref update reject a target that moved after observation" do
    Dir.mktmpdir("force-push-conformance") do |root|
      remote = File.join(root, "remote.git")
      seed = File.join(root, "seed")
      system("git", "init", "--quiet", "--bare", remote, exception: true)
      system("git", "init", "--quiet", "-b", "main", seed, exception: true)
      system("git", "-C", seed, "config", "user.email", "spec@example.test", exception: true)
      system("git", "-C", seed, "config", "user.name", "Spec", exception: true)
      shas = 3.times.map do |index|
        File.write(File.join(seed, "value"), index.to_s)
        system("git", "-C", seed, "add", "value", exception: true)
        system("git", "-C", seed, "commit", "--quiet", "-m", "commit #{index}", exception: true)
        `git -C #{Shellwords.escape(seed)} rev-parse HEAD`.strip
      end
      system("git", "-C", seed, "push", "--quiet", remote,
             "#{shas[0]}:refs/syrus/checkpoints/runs/1", "#{shas[2]}:refs/heads/feature", exception: true)
      user = Factories.user(github_token: "ghp_test_token")
      repository = Factories.repository(user:, owner: "acme", name: "widgets")
      allow(repository).to receive(:authenticated_push_url).and_return(remote)

      expect {
        GithubClient.new(user:, repository:).update_branch_ref(
          repository.slug, "feature", shas[0], expected_sha: shas[1], source_ref: "refs/syrus/checkpoints/runs/1"
        )
      }.to raise_error(GithubClient::RefLeaseFailed)
      expect(`git --git-dir=#{Shellwords.escape(remote)} rev-parse refs/heads/feature`.strip).to eq(shas[2])
    end
  end
end
