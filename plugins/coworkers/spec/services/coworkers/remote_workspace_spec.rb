require "rails_helper"

RSpec.describe Coworkers::RemoteWorkspace, :allow_host_execution do
  let_it_be(:user) { Factories.user }

  around do |example|
    Dir.mktmpdir("coworker-remote-spec-") do |root|
      @root = root
      @bare_remote = File.join(root, "coworker-homes.git")
      GitRunner.new.run("init", "--bare", @bare_remote)
      example.run
    end
  end

  def remote_workspace
    described_class.new(owner: "acme", name: "coworker-homes", user:, authenticated_url: @bare_remote)
  end

  def seed(remote, branch: "coworkers/maya")
    remote.seed!(
      branch: branch,
      files: { "SOUL.md" => "role: tester\n" },
      identity: Coworkers::GitIdentity.new(name: "Maya", handle: "maya")
    )
  end

  it "deletes a coworker branch when called outside a Git repository" do
    remote = remote_workspace
    seed(remote)
    caller_directory = File.join(@root, "not-a-repository")
    FileUtils.mkdir_p(caller_directory)

    Dir.chdir(caller_directory) { remote.delete!("coworkers/maya") }

    expect(remote.branch_exists?("coworkers/maya")).to be(false)
  end

  it "does not delete refs outside the coworker namespace" do
    remote = remote_workspace

    expect { remote.delete!("main") }
      .to raise_error(ArgumentError)
  end


  it "does not delete a ref that moves after its expected SHA was recorded" do
    remote = remote_workspace
    expected_sha = seed(remote)

    Dir.mktmpdir("coworker-ref-race-") do |checkout|
      GitRunner.new.run("clone", "--branch", "coworkers/maya", "--single-branch", @bare_remote, checkout)
      File.write(File.join(checkout, "SOUL.md"), "role: changed\n")
      git = GitRunner.new
      git.configure_author(Coworkers::GitIdentity.new(name: "Maya", handle: "maya"), chdir: checkout)
      git.run("add", "SOUL.md", chdir: checkout)
      git.run("commit", "-m", "Claim branch", chdir: checkout)
      git.run("push", @bare_remote, "HEAD:refs/heads/coworkers/maya", chdir: checkout)
    end
    changed_sha = remote.branch_sha("coworkers/maya")

    expect {
      remote.delete_if_matches!("coworkers/maya", expected_sha: expected_sha)
    }.to raise_error(Coworkers::RemoteWorkspace::RefChanged)
    expect(remote.branch_sha("coworkers/maya")).to eq(changed_sha)
  end

  it "deletes a ref atomically when its SHA still matches" do
    remote = remote_workspace
    expected_sha = seed(remote)

    remote.delete_if_matches!("coworkers/maya", expected_sha: expected_sha)

    expect(remote.branch_sha("coworkers/maya")).to be_nil
  end

  it "filters merged run refs without a Git process per ref" do
    git = GitRunner.new
    coworker = Coworkers::Coworker.create!(owner_user: user, name: "Maya", handle: "maya",
      workspace_repo: "https://github.com/acme/coworker-homes.git")
    remote = described_class.new(owner: "acme", name: "coworker-homes", user:, git:, authenticated_url: @bare_remote)
    prefix = "coworkers/run/#{coworker.id}-"
    sha = seed(remote)
    timestamp = git.run("show", "-s", "--format=%ct", sha, chdir: @bare_remote).to_i
    remote.seed!(branch: "#{prefix}999", files: { "SOUL.md" => "unmerged" },
      identity: Coworkers::GitIdentity.new(name: coworker.name, handle: coworker.handle))
    processes = 0
    allow(ProcessRunner).to receive(:new).and_wrap_original do |original, *args, **options|
      processes += 1
      original.call(*args, **options)
    end
    expected = []
    one, many = [ 1, 4 ].map do |additional|
      additional.times do
        branch = "#{prefix}#{expected.size + 1}"
        git.run("update-ref", "refs/heads/#{branch}", sha, chdir: @bare_remote)
        expected << { branch:, sha:, committed_at: Time.zone.at(timestamp) }
      end
      processes = 0
      refs = remote.merged_run_refs(home_branch: "coworkers/maya", run_prefix: prefix,
        guard: Coworkers::PushGuard.new(coworker:))
      expect(refs).to match_array(expected)
      processes
    end
    expect(many).to be <= one
  end
end
