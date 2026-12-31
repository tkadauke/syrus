require "rails_helper"
require "tmpdir"

# pr_open publishes the validated implementation head of a stacked child,
# replayed onto the live parent. These examples drive the real
# StackBaseFreshness barrier and the validated-head recovery over real git
# repositories, with only GitHub authentication and post-rebase graders
# stubbed.
#
# Regression: a stacked child's validated head removed three duplicate
# migrations its parent had introduced. While the child was being validated,
# the parent was stack-rebased and fixed the same duplicates itself. Replaying
# the child onto it dropped the child's only commit ("patch contents already
# upstream"), and pr_open then failed the fully validated Job with "workspace
# HEAD does not contain the validated implementation head" instead of filing
# it as no_changes.
RSpec.describe Steps::PrOpen, :ci_only do
  let(:git) { GitRunner.new(env: { "PATH" => "#{RbConfig::CONFIG.fetch('bindir')}:#{ENV.fetch('PATH')}" }) }
  let(:tmp) { Pathname.new(Dir.mktmpdir("pr-open-validated-head")) }
  let(:remote) { tmp.join("remote.git") }
  let(:upstream) { tmp.join("upstream") }
  let(:child) { tmp.join("child") }
  let(:parent_ref) { "syrus/parent" }
  let_it_be(:repository) { Factories.repository }
  let(:parent_job) do
    Factories.job(repository: repository, issue_number: 41).tap { |job| job.update!(branch_name: parent_ref, pr_number: 41) }
  end
  let(:job) do
    Factories.job(repository: repository, issue_number: nil, kind: "direct", parent_job: parent_job).tap do |job|
      job.update!(state: "running")
    end
  end
  let(:branch) { "syrus/direct-#{job.id}" }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "retry", agent_provider: "codex") }
  let(:implement_step) { Step.create!(workflow: workflow, kind: "implement", position: 0) }
  let(:pr_open_step) { Step.create!(workflow: workflow, kind: "pr_open", position: 1) }
  let(:run) { pr_open_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running") }
  let(:handler) { described_class.new(run) }

  after { FileUtils.rm_rf(tmp) }

  def sh(dir, *args) = git.run(*args, chdir: dir.to_s).strip

  def commit(dir, message)
    yield dir
    sh(dir, "add", "-A")
    sh(dir, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", message)
    sh(dir, "rev-parse", "HEAD")
  end

  def write(dir, file, content = file) = File.write(dir.join(file), content)

  def files_at(ref) = sh(child, "ls-tree", "-r", "--name-only", ref).split("\n")

  before do
    FileUtils.mkdir_p(tmp)
    sh(tmp, "init", "-q", "--bare", "-b", "main", remote.to_s)
    sh(tmp, "clone", "-q", remote.to_s, upstream.to_s)
    sh(upstream, "checkout", "-q", "-b", "main")
    commit(upstream, "base") { |dir| write(dir, "base.txt") }
    sh(upstream, "push", "-q", "origin", "main")
    sh(upstream, "checkout", "-q", "-b", "parent")
    # The parent's own work, including a duplicate migration it should not have.
    @parent_old = commit(upstream, "parent") do |dir|
      write(dir, "parent.txt")
      write(dir, "duplicate_migration.rb")
    end
    sh(upstream, "push", "-q", "origin", "HEAD:refs/heads/#{parent_ref}")

    sh(tmp, "clone", "-q", "--branch", parent_ref, remote.to_s, child.to_s)
    sh(child, "config", "user.name", "t")
    sh(child, "config", "user.email", "t@example.com")
    sh(child, "checkout", "-q", "-b", branch)

    # The workspace was prepared from the parent head an earlier attempt also
    # recorded; this attempt's own record is overwritten as the parent moves.
    Workflow.create!(job: job, trigger_kind: "initial", state: "failed").set_artifact!(
      StackBaseFreshness::PREPARED_ARTIFACT, { "ref" => parent_ref, "sha" => @parent_old }
    )
    StackBaseFreshness.record_prepared!(workflow, ref: parent_ref, sha: @parent_old)

    workspace = prepared_step_workspace(workflow, setup: true, path: child, branch_name: branch, base_ref: "origin/#{parent_ref}")
    allow(workspace).to receive(:ensure_commits_present!).and_return([])
    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(handler).to receive(:authenticated_git).and_yield(remote.to_s)
    allow(handler).to receive(:open_pr) { throw :opening_pr }
    allow(handler).to receive(:restore_run_checkpoint_if_needed!).and_return(false)
    allow(handler).to receive(:recover_validated_head_dropped_from_publication!).and_wrap_original do |recover|
      @before_recovery = sh(child, "rev-parse", "HEAD")
      recover.call
    end
    allow(handler).to receive(:pr_base_branch).and_return(parent_ref)
    allow(handler).to receive(:post_rebase_validation_passed?).and_return(true)
    allow(handler).to receive(:fetch_pr_base_ref!) do |_git, base|
      sh(child, "fetch", "-q", "origin", "+refs/heads/#{base}:refs/remotes/origin/#{base}")
      "refs/remotes/origin/#{base}"
    end
  end

  # A stack rebase moves the parent onto a newer main and force-pushes it.
  def rewrite_parent!(fix_duplicate: false)
    sh(upstream, "checkout", "-q", "main")
    commit(upstream, "main moves") { |dir| write(dir, "main2.txt") }
    sh(upstream, "push", "-q", "origin", "main")
    sh(upstream, "checkout", "-q", "parent")
    sh(upstream, "-c", "user.name=t", "-c", "user.email=t@example.com", "rebase", "-q", "main")
    commit(upstream, "parent drops its duplicate migration") { |dir| FileUtils.rm(dir.join("duplicate_migration.rb")) } if fix_duplicate
    sh(upstream, "push", "-q", "--force", "origin", "HEAD:refs/heads/#{parent_ref}")
    sh(upstream, "rev-parse", "HEAD")
  end

  def validated!(sha)
    implement_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded", head_sha: sha)
  end

  it "files a validated head whose changes the restacked parent already made as no_changes" do
    validated = commit(child, "Remove duplicate migration") { |dir| FileUtils.rm(dir.join("duplicate_migration.rb")) }
    validated!(validated)
    # summarize relabels the commit; the tree stays the validated one.
    sh(child, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--amend", "-m", "Add administrator policies")
    live = rewrite_parent!(fix_duplicate: true)

    handler.call

    expect(@before_recovery).to eq(live)
    expect(sh(remote, "rev-parse", "refs/heads/#{branch}")).to eq(live)
    apply_pending_job_closures!
    expect(job.reload.closure_reason).to eq("not_needed")
    expect(workflow.reload.artifact("no_pr_reason")).to include(
      "reason" => "empty_publication_branch", "validated_head" => validated,
      "validated_changes" => "already_in_base", "validated_own_base" => @parent_old,
      "validated_paths" => [ "duplicate_migration.rb" ]
    )
    expect(workflow.artifact(described_class::VALIDATED_HEAD_RESTORED_ARTIFACT)).to be_nil
  end

  it "restores a validated head the publication lost and replays it onto the live parent in the same Run" do
    validated = commit(child, "Add feature") { |dir| write(dir, "feature.rb") }
    validated!(validated)
    # The workspace was rebuilt from the parent without the implementation.
    sh(child, "reset", "-q", "--hard", @parent_old)
    live = rewrite_parent!

    expect { handler.call }.to throw_symbol(:opening_pr)
    expect(@before_recovery).to eq(live)

    head = sh(child, "rev-parse", "HEAD")
    expect(sh(child, "merge-base", "--is-ancestor", live, head)).to eq("")
    expect(files_at(head)).to include("feature.rb", "main2.txt", "parent.txt")
    expect(sh(child, "rev-parse", "--abbrev-ref", "HEAD")).to eq(branch)
    expect(sh(remote, "rev-parse", "refs/heads/#{branch}")).to eq(head)
    expect(workflow.reload.artifact(described_class::VALIDATED_HEAD_RESTORED_ARTIFACT)).to include(
      "status" => "lost", "validated_head" => validated, "own_base" => @parent_old, "lost_publication_head" => live
    )
    expect(job.reload.closure_reason).to be_nil
  end

  it "hands a restored validated head that conflicts with the live parent to the agent rebase branch" do
    validated = commit(child, "Edit parent file") { |dir| write(dir, "parent.txt", "child edit") }
    validated!(validated)
    sh(child, "reset", "-q", "--hard", @parent_old)
    sh(upstream, "checkout", "-q", "parent")
    commit(upstream, "parent edits its file") { |dir| write(dir, "parent.txt", "parent edit") }
    live = rewrite_parent!

    expect { handler.call }
      .to raise_error(described_class::StackBaseRebaseConflict)
    expect(@before_recovery).to eq(live)
    expect(pr_open_step.reload.details).to include("failure_code" => "stack_base_rebase_conflict")
    expect(workflow.reload.artifact("stack_base_rebase_conflict")).to include("prepared_sha" => @parent_old)
    expect(sh(child, "rev-parse", "HEAD")).to eq(validated) # the agent starts from the validated head
  end

  it "leaves an ordinary publication that carries its validated head alone" do
    validated = commit(child, "Add feature") { |dir| write(dir, "feature.rb") }
    validated!(validated)
    rewrite_parent!

    expect { handler.call }.to throw_symbol(:opening_pr)

    expect(sh(child, "rev-parse", "HEAD")).to eq(@before_recovery)
    expect(sh(remote, "rev-parse", "refs/heads/#{branch}")).to eq(@before_recovery)
    expect(workflow.reload.artifact(described_class::VALIDATED_HEAD_RESTORED_ARTIFACT)).to be_nil
  end
end
