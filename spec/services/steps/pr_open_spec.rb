require "rails_helper"

RSpec.describe Steps::PrOpen, :ci_only do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job(repository: repository, issue_number: 42) }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "retry", agent_provider: workflow_provider) }
  let(:workflow_provider) { "claude" }
  let!(:implement_step) { Step.create!(workflow: workflow, kind: "implement", position: 0) }
  let!(:pr_open_step) { Step.create!(workflow: workflow, kind: "pr_open", position: 1) }

  def branch_truth_result(relation, outcome, remote_sha:, local_sha: nil)
    BranchTruth::Result.new(
      relation: relation, outcome: outcome, local_sha: local_sha, remote_sha: remote_sha, base_sha: nil,
      local_fresh: nil, remote_fresh: nil, evidence: {}
    )
  end

  # Examples that drive pr_open through a scripted GitRunner double cannot run
  # BranchTruth's real git reads. Those examples script a remote that is
  # neither the local head nor its ancestor, so classify it as the different-
  # content divergence they assert on; BranchTruth itself is covered on real
  # repositories in spec/services/branch_truth_spec.rb, and the examples below
  # stub the other outcomes explicitly.
  before do
    allow(BranchTruth).to receive(:classify).and_wrap_original do |original, **kwargs|
      if kwargs[:git].is_a?(RSpec::Mocks::TestDouble)
        branch_truth_result(:diverged, :ambiguous, remote_sha: kwargs[:remote])
      else
        original.call(**kwargs)
      end
    end
    allow_any_instance_of(described_class).to receive(:publication_base_ref).and_return(nil)
  end

  def stub_new_pr(client, number)
    allow(client).to receive(:open_pull_request_for_head).and_return(nil)
    allow(client).to receive(:head_ahead_of_base?).and_return(true)
    allow(client).to receive(:create_pull_request).and_return(Struct.new(:number).new(number))
  end

  def composed_body_for(provider:, turns:)
    Run.create!(
      job: job,
      step: implement_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: provider,
      agent_turns: turns
    )
    pr_open_run = Run.create!(
      job: job,
      step: pr_open_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )

    workflow.set_artifact!("pr_title", "Title")
    workflow.set_artifact!("pr_body", "Body")
    handler = described_class.new(pr_open_run)
    allow(handler).to receive(:workspace).and_return(prepared_step_workspace(workflow))
    allow(handler).to receive(:push_branch).and_return(:pushed)
    allow(handler).to receive(:close_empty_new_publication_branch!).and_return(false)
    client = GithubClient.new(user: user, access_token: "token")
    allow(GithubClient).to receive(:for_authorship).and_return(client)
    allow(client).to receive(:open_pull_request_for_head).and_return(nil)
    allow(client).to receive(:head_ahead_of_base?).and_return(true)
    allow(client).to receive(:create_pull_request) { |_, body:, **| throw :submitted, body }

    catch(:submitted) { handler.call }
  end

  describe "report comment upserts" do
    let(:user) { Factories.user(github_handle: "operator") }
    let(:run) do
      pr_open_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind,
                                state: "running", iteration: pr_open_step.iteration)
    end
    let(:handler) { described_class.new(run) }
    let(:client) { GithubClient.new(user: user, access_token: "ghp_test") }

    before do
      job.update!(pr_number: 42)
      allow(GithubClient).to receive(:for_authorship).and_return(client)
    end

    context "with a dependency audit report" do
      let(:marker) { DependencyAuditReport::PrCommentFormatter::MARKER }
      let(:artifact) { :dependency_audit }

      before do
        allow(handler).to receive(:workspace).and_return(prepared_step_workspace(workflow))
        allow(handler).to receive(:push_branch).and_return(:pushed)
        allow(handler).to receive(:refresh_stack_footer)
      end
      it "does not update a foreign dependency audit comment containing the marker" do
        workflow.set_artifact!(artifact.to_s, { "pr_comment_body" => "#{marker}\nnew report" })
        foreign_comment = double(id: 6, user: double(login: "reviewer"), body: "#{marker}\nquoted report")
        allow(client).to receive(:pr_issue_comments).and_return([ foreign_comment ])

        expect(client).not_to receive(:update_issue_comment)
        expect(client).to receive(:add_issue_comment).with(repository.slug, 42, "#{marker}\nnew report")
        allow(GithubClient).to receive(:for_authorship).with(hash_including(repository: repository, job: job)).and_return(client)

        handler.call
      end

      it "posts a new dependency audit comment when updating the owned comment fails" do
        workflow.set_artifact!(artifact.to_s, { "pr_comment_body" => "#{marker}\nnew report" })
        owned_comment = double(id: 7, user: double(login: "operator"), body: "#{marker}\nold report")
        allow(client).to receive(:pr_issue_comments).and_return([ owned_comment ])
        allow(client).to receive(:update_issue_comment).and_raise(RuntimeError, "forbidden")

        expect(client).to receive(:add_issue_comment).with(repository.slug, 42, "#{marker}\nnew report")

        handler.call
      end
    end
  end

  it "includes the authoring agent and turn count for Claude-authored PRs" do
    body = composed_body_for(provider: "claude", turns: 7)

    expect(body).to include("*Authored by Claude (Run took 7 turn(s), trigger=retry). Review carefully.*")
  end

  it "includes the authoring agent but omits turn count for Codex-authored PRs" do
    body = composed_body_for(provider: "codex", turns: 1)

    expect(body).to include("*Authored by Codex (trigger=retry). Review carefully.*")
    expect(body).not_to include("Run took")
  end

  it "appends a Test Plan section with a checkout command when the workflow has a test_plan artifact" do
    workflow.set_artifact!("test_plan", {
      steps: [ "Run bin/rspec spec/services/steps/pr_open_spec.rb", "Open /jobs/42 and inspect the PR body." ],
      notes: "Exercise the artifact-backed PR copy path."
    })

    body = composed_body_for(provider: "codex", turns: 1)

    expect(body).to include(<<~MARKDOWN.strip)
      ## Test Plan

      ```sh
      syrus checkout #{job.slug}
      ```
    MARKDOWN
    expect(body).to include("- Run bin/rspec spec/services/steps/pr_open_spec.rb")
    expect(body).to include("- Open /jobs/42 and inspect the PR body.")
    expect(body).to include("Exercise the artifact-backed PR copy path.")
  end

  it "includes a Latin Publilius Syrus blockquote in the composed body" do
    body = composed_body_for(provider: "claude", turns: 3)

    expect(body).to match(/^> \*"[^"]+"/)
    expect(body).to include("[Publilius Syrus](https://en.wikipedia.org/wiki/Publilius_Syrus)")
  end

  it "places the Latin quote immediately before the --- separator" do
    body = composed_body_for(provider: "claude", turns: 3)

    lines = body.lines.map(&:chomp)
    separator_index = lines.index("---")
    expect(separator_index).to be_present
    quote_line = lines[0...separator_index].reverse.find { |l| l.start_with?(">") }
    expect(quote_line).to match(/^> \*"[^"]+"/)
  end

  it "persists the Job's :implemented state after opening a new PR" do
    job.update!(state: "running")
    pr_open_run = Run.create!(
      job: job,
      step: pr_open_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    workspace = prepared_step_workspace(workflow, setup: true, branch_name: "syrus/issue-42-#{job.id}", base_ref: "origin/main")
    fake_client = GithubClient.new(user: user, access_token: "tok")
    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:push_branch)
    allow(handler).to receive(:close_empty_new_publication_branch!).and_return(false)
    allow(handler).to receive(:pr_title_and_body).and_return([ "T", "B" ])
    allow(GithubClient).to receive(:for).and_return(fake_client)
    allow(GithubClient).to receive(:for_authorship).and_return(fake_client)
    stub_new_pr(fake_client, 100)

    handler.call

    expect(job.reload.state).to eq("implemented")
  end

  it "persists the Job's :implemented state on the idempotent retry path (PR already exists)" do
    job.update!(state: "running", pr_number: 77)
    pr_open_run = Run.create!(
      job: job,
      step: pr_open_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    workspace = prepared_step_workspace(workflow, setup: true, branch_name: "syrus/issue-42-#{job.id}", base_ref: "origin/main")
    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:push_branch)
    expect(PullRequestOpener).not_to receive(:new)

    handler.call

    expect(job.reload.state).to eq("implemented")
  end

  it "treats a successful coding_handoff_fix run as the validated publication head" do
    workflow.update!(trigger_kind: "coding_handoff")
    fix_step = Step.create!(workflow: workflow, kind: "coding_handoff_fix", position: 2, state: "succeeded")
    Run.create!(
      job: job,
      step: fix_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "succeeded",
      head_sha: "latest-fix-head"
    )
    pr_open_run = Run.create!(
      job: job,
      step: pr_open_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )

    handler = described_class.new(pr_open_run)

    expect(handler.send(:expected_publication_head_sha)).to eq("latest-fix-head")
  end

  it "continues when stack footer refresh gets a transient GitHub 502 after opening the PR" do
    parent = Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 41,
      state: "implemented",
      branch_name: "syrus/issue-41-parent",
      pr_number: 3455,
      pr_repository_id: repository.id
    )
    job.update!(state: "running", parent_job: parent, pr_number: nil, pr_repository_id: nil)
    pr_open_run = Run.create!(
      job: job,
      step: pr_open_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    branch = "syrus/issue-42-#{job.id}"
    workspace = prepared_step_workspace(workflow, setup: true, branch_name: branch, base_ref: "origin/main")
    opener_client = GithubClient.new(user: user, access_token: "ghp_test")
    footer_client = GithubClient.new(user: user, access_token: "ghp_test")
    error = Octokit::BadGateway.new(
      method: :patch,
      url: "https://api.github.com/repos/#{repository.slug}/pulls/3455",
      status: 502,
      body: "Bad Gateway"
    )

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:push_branch)
    # Freshness is covered by the "stacked-parent freshness barrier" examples.
    allow(handler).to receive(:ensure_stack_base_fresh!)
    allow(handler).to receive(:confirm_published_stack_base!)
    allow(handler).to receive(:close_empty_new_publication_branch!).and_return(false)
    allow(handler).to receive(:pr_title_and_body).and_return([ "Stack child", "Body" ])
    allow(GithubClient).to receive(:for_authorship).with(repository: repository, job: job).and_return(opener_client)
    stub_new_pr(opener_client, 3456)
    allow(GithubClient).to receive(:for).with(repository: repository, user: job.user).and_return(footer_client)
    allow(footer_client).to receive(:pull_request)
      .with(repository.slug, 3455, bypass_cache: true)
      .and_return(double(body: "Parent body"))
    allow(footer_client).to receive(:pull_request)
      .with(repository.slug, 3456, bypass_cache: true)
      .and_return(double(body: "Child body"))
    allow(footer_client).to receive(:update_pull_request_body)
      .with(repository.slug, 3455, anything)
      .and_raise(error)
    allow(footer_client).to receive(:update_pull_request_body)
      .with(repository.slug, 3456, anything)

    expect { handler.call }.not_to raise_error

    expect(job.reload.pr_number).to eq(3456)
    expect(job.state).to eq("implemented")
    expect(workflow.reload.artifact("stack_footer_refresh_warning")).to include(
      "job_id" => parent.id,
      "pr_number" => 3455,
      "repository" => repository.slug,
      "error_class" => "Octokit::BadGateway"
    )
  end

  it "replaces a stale unpublished remote branch with force-with-lease before opening the first PR" do
    job.update!(state: "running", pr_number: nil, fork_review_pr_number: nil)
    pr_open_run = Run.create!(
      job: job,
      step: pr_open_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    branch = "syrus/issue-42-#{job.id}"
    path = Pathname.new("/tmp/syrus-pr-open-spec")
    workspace = prepared_step_workspace(workflow, setup: true, branch_name: branch, path: path, base_ref: "origin/main")
    client = GithubClient.new(user: user, access_token: "token")
    git = instance_double(GitRunner)
    push_url = repository.authenticated_push_url("token")
    rejection = GitRunner::GitError.new(
      [ "push", push_url, "HEAD:refs/heads/#{branch}" ],
      1,
      "! [rejected] HEAD -> #{branch} (non-fast-forward)", kind: :push_rejected
    )

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(handler).to receive(:close_empty_new_publication_branch!).and_return(false)
    allow(handler).to receive(:pr_title_and_body).and_return([ "T", "B" ])
    allow(GithubClient).to receive(:for).with(repository: repository, user: job.user).and_return(client)
    allow(GithubClient).to receive(:for_authorship).with(repository: repository, job: job).and_return(client)
    stub_new_pr(client, 100)
    allow(git).to receive(:run)
      .with("push", push_url, "HEAD:refs/heads/#{branch}", chdir: path.to_s)
      .and_raise(rejection)
    allow(git).to receive(:run).with(
      "fetch",
      push_url,
      "+refs/heads/#{branch}:refs/remotes/origin/#{branch}",
      chdir: path.to_s
    ).and_return("")
    allow(git).to receive(:run)
      .with("rev-parse", "refs/remotes/origin/#{branch}", chdir: path.to_s)
      .and_return("remote-sha\n")
    allow(git).to receive(:run)
      .with("rev-parse", "HEAD", chdir: path.to_s)
      .and_return("local-sha\n")
    expect(git).to receive(:run).with(
      "push",
      "--force-with-lease=refs/heads/#{branch}:remote-sha",
      push_url,
      "HEAD:refs/heads/#{branch}",
      chdir: path.to_s
    ).and_return("")

    handler.call

    expect(job.reload.pr_number).to eq(100)
    expect(workflow.reload.artifact("pr_open_force_pushed_unopened_branch")).to include(
      "branch" => branch,
      "remote_sha" => "remote-sha",
      "local_sha" => "local-sha"
    )
    expect(workflow.artifact("branch_divergence")).to be_nil
  end

  it "recovers a stale unpublished local-mode handoff branch before opening the first PR" do
    chat_session = ChatSession.create!(user: user, repository: repository, mode: "local")
    branch = "syrus/local-handoff-#{job.id}"
    job.update_columns(issue_title: "Local handoff")
    job.update!(
      state: "running",
      kind: "direct",
      issue_number: nil,
      linked_chat_id: chat_session.id,
      branch_name: branch,
      pr_number: nil,
      fork_review_pr_number: nil
    )
    handoff_workflow = Workflow.create!(job: job, trigger_kind: "local_mode_handoff", agent_provider: workflow.agent_provider)
    grader_step = Step.create!(workflow: handoff_workflow, kind: "grader_collect", position: 0, state: "succeeded")
    handoff_pr_open_step = Step.create!(workflow: handoff_workflow, kind: "pr_open", position: 1)
    Run.create!(
      job: job,
      step: grader_step,
      trigger_kind: handoff_workflow.trigger_kind,
      agent_provider: handoff_workflow.agent_provider,
      state: "succeeded",
      head_sha: "local-sha"
    )
    pr_open_run = Run.create!(
      job: job,
      step: handoff_pr_open_step,
      trigger_kind: handoff_workflow.trigger_kind,
      agent_provider: handoff_workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    path = Pathname.new("/tmp/syrus-pr-open-spec")
    workspace = prepared_step_workspace(workflow, setup: true, branch_name: branch, path: path, base_ref: "origin/main")
    client = GithubClient.new(user: user, access_token: "token")
    git = instance_double(GitRunner)
    push_url = repository.authenticated_push_url("token")
    rejection = GitRunner::GitError.new(
      [ "push", push_url, "HEAD:refs/heads/#{branch}" ],
      1,
      "! [rejected] HEAD -> #{branch} (non-fast-forward)", kind: :push_rejected
    )

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(handler).to receive(:close_empty_new_publication_branch!).and_return(false)
    allow(handler).to receive(:pr_title_and_body).and_return([ "Local handoff", "Green local-mode work" ])
    allow(GithubClient).to receive(:for).with(repository: repository, user: job.user).and_return(client)
    allow(GithubClient).to receive(:for_authorship).with(repository: repository, job: job).and_return(client)
    stub_new_pr(client, 321)
    allow(git).to receive(:run)
      .with("push", push_url, "HEAD:refs/heads/#{branch}", chdir: path.to_s)
      .and_raise(rejection)
    allow(git).to receive(:run).with(
      "fetch",
      push_url,
      "+refs/heads/#{branch}:refs/remotes/origin/#{branch}",
      chdir: path.to_s
    ).and_return("")
    allow(git).to receive(:run)
      .with("rev-parse", "refs/remotes/origin/#{branch}", chdir: path.to_s)
      .and_return("remote-sha\n")
    allow(git).to receive(:run)
      .with("rev-parse", "HEAD", chdir: path.to_s)
      .and_return("local-sha\n")
    expect(git).to receive(:run).with(
      "push",
      "--force-with-lease=refs/heads/#{branch}:remote-sha",
      push_url,
      "HEAD:refs/heads/#{branch}",
      chdir: path.to_s
    ).and_return("")

    handler.call

    expect(job.reload.pr_number).to eq(321)
    expect(job.state).to eq("implemented")
    expect(handoff_workflow.reload.artifact("pr_open_force_pushed_unopened_branch")).to include(
      "branch" => branch,
      "remote_sha" => "remote-sha",
      "local_sha" => "local-sha"
    )
    expect(handoff_workflow.artifact("branch_divergence")).to be_nil
  end

  it "closes a direct initial Job as not_needed when the publication branch matches the effective base" do
    direct_job = Factories.job_record(
      user: user,
      repository: repository,
      kind: "direct",
      issue_number: nil,
      issue_title: "Direct task",
      state: "running"
    )
    direct_workflow = Workflow.create!(job: direct_job, trigger_kind: "initial", agent_provider: workflow.agent_provider)
    direct_implement_step = Step.create!(workflow: direct_workflow, kind: "implement", position: 0)
    direct_pr_open_step = Step.create!(workflow: direct_workflow, kind: "pr_open", position: 1)
    Run.create!(
      job: direct_job,
      step: direct_implement_step,
      trigger_kind: direct_workflow.trigger_kind,
      agent_provider: direct_workflow.agent_provider,
      state: "succeeded",
      head_sha: "same-sha"
    )
    pr_open_run = Run.create!(
      job: direct_job,
      step: direct_pr_open_step,
      trigger_kind: direct_workflow.trigger_kind,
      agent_provider: direct_workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    path = Pathname.new("/tmp/syrus-pr-open-spec")
    branch = "syrus/direct-#{direct_job.id}"
    workspace = prepared_step_workspace(workflow, setup: true, branch_name: branch, path: path, base_ref: "origin/main")
    git = instance_double(GitRunner)
    client = GithubClient.new(user: user, access_token: "token")
    fetch_url = repository.authenticated_push_url("token")

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:push_branch).and_return(:pushed)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:for).with(repository: repository, user: direct_job.user).and_return(client)
    allow(git).to receive(:run).with(
      "fetch",
      fetch_url,
      "+refs/heads/main:refs/remotes/origin/main",
      chdir: path.to_s
    ).and_return("")
    allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: path.to_s).and_return("same-sha\n")
    allow(git).to receive(:run).with("diff", "--name-only", "refs/remotes/origin/main...HEAD", chdir: path.to_s).and_return("\n")
    expect(PullRequestOpener).not_to receive(:new)

    handler.call

    apply_pending_job_closures!
    expect(direct_job.reload).to be_closed
    expect(direct_job.closure_reason).to eq("not_needed")
    expect(direct_workflow.reload.artifact("no_pr_reason")).to include(
      "reason" => "empty_publication_branch",
      "base_branch" => "main",
      "base_ref" => "refs/remotes/origin/main",
      "branch" => branch,
      "publication_head" => "same-sha",
      "validated_head" => "same-sha"
    )
  end

  it "does not call GitHub PR creation after force-pushing an unpublished retry branch that is empty against base" do
    job.update_columns(issue_title: "Retry task")
    job.update!(state: "running", kind: "direct", issue_number: nil, pr_number: nil, fork_review_pr_number: nil)
    pr_open_run = Run.create!(
      job: job,
      step: pr_open_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    Run.create!(
      job: job,
      step: implement_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "succeeded",
      head_sha: "local-sha"
    )
    handler = described_class.new(pr_open_run)
    branch = "syrus/direct-#{job.id}"
    path = Pathname.new("/tmp/syrus-pr-open-spec")
    workspace = prepared_step_workspace(workflow, setup: true, branch_name: branch, path: path, base_ref: "origin/main")
    client = GithubClient.new(user: user, access_token: "token")
    git = instance_double(GitRunner)
    push_url = repository.authenticated_push_url("token")
    rejection = GitRunner::GitError.new(
      [ "push", push_url, "HEAD:refs/heads/#{branch}" ],
      1,
      "! [rejected] HEAD -> #{branch} (non-fast-forward)", kind: :push_rejected
    )

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:for).with(repository: repository, user: job.user).and_return(client)
    allow(git).to receive(:run)
      .with("push", push_url, "HEAD:refs/heads/#{branch}", chdir: path.to_s)
      .and_raise(rejection)
    allow(git).to receive(:run).with(
      "fetch",
      push_url,
      "+refs/heads/#{branch}:refs/remotes/origin/#{branch}",
      chdir: path.to_s
    ).and_return("")
    allow(git).to receive(:run)
      .with("rev-parse", "refs/remotes/origin/#{branch}", chdir: path.to_s)
      .and_return("remote-sha\n")
    allow(git).to receive(:run)
      .with("rev-parse", "HEAD", chdir: path.to_s)
      .and_return("local-sha\n")
    allow(git).to receive(:run).with(
      "push",
      "--force-with-lease=refs/heads/#{branch}:remote-sha",
      push_url,
      "HEAD:refs/heads/#{branch}",
      chdir: path.to_s
    ).and_return("")
    allow(git).to receive(:run).with(
      "fetch",
      push_url,
      "+refs/heads/main:refs/remotes/origin/main",
      chdir: path.to_s
    ).and_return("")
    allow(git).to receive(:run).with("diff", "--name-only", "refs/remotes/origin/main...HEAD", chdir: path.to_s).and_return("\n")
    expect(PullRequestOpener).not_to receive(:new)

    handler.call

    apply_pending_job_closures!
    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("not_needed")
    expect(workflow.reload.artifact("pr_open_force_pushed_unopened_branch")).to include(
      "branch" => branch,
      "remote_sha" => "remote-sha",
      "local_sha" => "local-sha"
    )
    expect(workflow.artifact("no_pr_reason")).to include(
      "base_branch" => "main",
      "branch" => branch,
      "publication_head" => "local-sha"
    )
  end

  it "opens a PR for a non-empty direct retry publication branch" do
    job.update_columns(issue_title: "Retry task")
    job.update!(state: "running", kind: "direct", issue_number: nil, pr_number: nil)
    Run.create!(
      job: job,
      step: implement_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "succeeded",
      head_sha: "feature-sha"
    )
    pr_open_run = Run.create!(
      job: job,
      step: pr_open_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    path = Pathname.new("/tmp/syrus-pr-open-spec")
    branch = "syrus/direct-#{job.id}"
    workspace = prepared_step_workspace(workflow, setup: true, branch_name: branch, path: path, base_ref: "origin/main")
    git = instance_double(GitRunner)
    client = GithubClient.new(user: user, access_token: "token")
    fetch_url = repository.authenticated_push_url("token")

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:push_branch).and_return(:pushed)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(handler).to receive(:pr_title_and_body).and_return([ "Retry title", "Retry body" ])
    allow(GithubClient).to receive(:for).with(repository: repository, user: job.user).and_return(client)
    allow(GithubClient).to receive(:for_authorship).with(repository: repository, job: job).and_return(client)
    allow(git).to receive(:run).with(
      "fetch",
      fetch_url,
      "+refs/heads/main:refs/remotes/origin/main",
      chdir: path.to_s
    ).and_return("")
    allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: path.to_s).and_return("feature-sha\n")
    allow(git).to receive(:run)
      .with("diff", "--name-only", "refs/remotes/origin/main...HEAD", chdir: path.to_s)
      .and_return("app/models/job.rb\n")
    stub_new_pr(client, 456)

    handler.call

    expect(job.reload.pr_number).to eq(456)
    expect(workflow.reload.artifact("no_pr_reason")).to be_nil
  end

  # A Job's work branch lives only in the workspace until pr_open pushes it,
  # and workspaces are node-local while Runs go to whichever worker is free. A
  # Workflow that hops between `implement` and here gets a fresh clone off the
  # base with no implementation in it. RunCheckpointPublisher already pushes
  # every mutation step's commit to a durable ref for exactly this case, and
  # only summarize/summarize_amend ever restored from it -- so the one step
  # that publishes the branch was the one that could not recover.
  # the empty-workspace PR-open regressions all reached here empty.
  it "restores the validated implementation from its checkpoint before publishing" do
    job.update!(state: "running", kind: "direct", issue_number: nil, pr_number: nil)
    implement_run = Run.create!(
      job: job, step: implement_step, trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider, state: "succeeded", head_sha: "validated-sha"
    )
    pr_open_run = Run.create!(
      job: job, step: pr_open_step, trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    allow(handler).to receive(:workspace).and_return(
      prepared_step_workspace(workflow, setup: true, branch_name: "syrus/direct-#{job.id}", path: Pathname.new("/tmp/syrus-pr-open-spec"), base_ref: "origin/main")
    )
    allow(handler).to receive(:push_branch).and_return(:pushed)
    allow(handler).to receive(:close_empty_new_publication_branch!).and_return(true)
    allow(handler).to receive(:recover_validated_head_dropped_from_publication!)
    # The hop leaves a fresh clone with nothing of its own; that is the state
    # this restore exists for.
    allow(handler).to receive(:workflow_branch_has_commits_ahead_of_base?).and_return(false)
    allow(handler).to receive(:restore_run_checkpoint_if_needed!)

    handler.call

    expect(handler).to have_received(:restore_run_checkpoint_if_needed!)
      .with(implement_run, context: "pr_open")
  end

  # Stubbing the restore proved it was *called*, not that it *works*. It did
  # not: Steps::PrOpen and Steps::Push each define their own
  # `authenticated_git(git, operation_type)`, shadowing the one-argument helper
  # in Steps::Base that the restore uses -- so the real call raised
  # `ArgumentError: wrong number of arguments (given 1, expected 2)` in exactly
  # the two steps that publish a branch. the empty-workspace PR-open regression failed four times this way
  # after the fix was deployed, with the error swallowed by the opportunistic
  # rescue.
  it "can actually reach the checkpoint fetch from pr_open" do
    job.update!(state: "running", kind: "direct", issue_number: nil, pr_number: nil)
    implement_run = Run.create!(
      job: job, step: implement_step, trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider, state: "succeeded", head_sha: "validated-sha"
    )
    RunCheckpoint.create!(
      run: implement_run, workflow: workflow, step: implement_step, job: job,
      repository: repository, user: job.user, step_kind: implement_step.kind,
      commit_sha: "validated-sha",
      remote_ref: "refs/syrus/checkpoints/runs/#{implement_run.id}",
      status: "published", published_at: Time.current
    )
    pr_open_run = Run.create!(
      job: job, step: pr_open_step, trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    path = Pathname.new("/tmp/syrus-pr-open-spec")
    allow(handler).to receive(:workspace).and_return(
      prepared_step_workspace(workflow, setup: true, branch_name: "syrus/direct-#{job.id}", path: path, base_ref: "origin/main")
    )
    allow(handler).to receive(:workspace_contains_sha?).and_return(false)
    allow(handler).to receive(:workflow_branch_contains_sha?).and_return(false)
    allow(handler).to receive(:checkout_workflow_branch_at!)
    git = instance_double(GitRunner)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(git).to receive(:run).and_return("validated-sha\n")
    # Nothing ahead of base: the worker-hop state the restore exists to repair.
    # Declared after the catch-all so this narrower stub is the one that matches.
    allow(git).to receive(:run)
      .with("rev-list", "--count", "origin/main..refs/heads/syrus/direct-#{job.id}", chdir: path.to_s)
      .and_return("0\n")
    allow(GitRunner).to receive(:new).and_return(git)
    allow(GithubAuthenticatedGit).to receive(:run).and_yield("https://push.example/repo.git")

    allow(handler).to receive(:push_branch) { throw :ready_to_publish }
    allow(handler).to receive(:recover_validated_head_dropped_from_publication!)
    expect { handler.call }.to throw_symbol(:ready_to_publish)

    expect(GithubAuthenticatedGit).to have_received(:run)
      .with(hash_including(operation_type: "git_checkpoint_restore"))
  end

  # The recovery is opportunistic. If it cannot run, the step must behave
  # exactly as it did before rather than turning a repairable state into a
  # worse failure -- close_empty_new_publication_branch! still guards the
  # outcome.
  it "publishes as before when the checkpoint restore cannot run" do
    job.update!(state: "running", kind: "direct", issue_number: nil, pr_number: nil)
    Run.create!(
      job: job, step: implement_step, trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider, state: "succeeded", head_sha: "validated-sha"
    )
    pr_open_run = Run.create!(
      job: job, step: pr_open_step, trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    allow(handler).to receive(:workspace).and_return(
      prepared_step_workspace(workflow, setup: true, branch_name: "syrus/direct-#{job.id}", path: Pathname.new("/tmp/syrus-pr-open-spec"), base_ref: "origin/main")
    )
    allow(handler).to receive(:push_branch).and_return(:pushed)
    allow(handler).to receive(:close_empty_new_publication_branch!).and_return(true)
    allow(handler).to receive(:recover_validated_head_dropped_from_publication!)
    allow(handler).to receive(:restore_run_checkpoint_if_needed!).and_raise(Errno::ENOENT, "/tmp/syrus-pr-open-spec")

    expect { handler.call }.not_to raise_error
  end

  # Every recoverable "empty branch without the validated head" case is
  # repaired before the push (spec/services/steps/pr_open_validated_head_spec.rb).
  # Only a validated head that no checkpoint, branch or snapshot still holds
  # is left, and that names both heads instead of publishing or closing.
  it "fails with the validated and publication heads when the validated head is no longer available" do
    job.update_columns(issue_title: "Retry task")
    job.update!(state: "running", kind: "direct", issue_number: nil, pr_number: nil)
    Run.create!(
      job: job,
      step: implement_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "succeeded",
      head_sha: "validated-sha"
    )
    pr_open_run = Run.create!(
      job: job,
      step: pr_open_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    path = Pathname.new("/tmp/syrus-pr-open-spec")
    branch = "syrus/direct-#{job.id}"
    workspace = prepared_step_workspace(workflow, setup: true, branch_name: branch, path: path, base_ref: "origin/main")
    git = instance_double(GitRunner)
    client = GithubClient.new(user: user, access_token: "token")
    fetch_url = repository.authenticated_push_url("token")

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:push_branch).and_return(:pushed)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:for).with(repository: repository, user: job.user).and_return(client)
    allow(git).to receive(:run).with(
      "fetch",
      fetch_url,
      "+refs/heads/main:refs/remotes/origin/main",
      chdir: path.to_s
    ).and_return("")
    allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: path.to_s).and_return("publication-sha\n")
    allow(git).to receive(:run).with("diff", "--name-only", "refs/remotes/origin/main...HEAD", chdir: path.to_s).and_return("\n")
    allow(git).to receive(:run)
      .with("merge-base", "--is-ancestor", "validated-sha", "HEAD", chdir: path.to_s)
      .and_raise(GitRunner::GitError.new([ "merge-base" ], 1, "not ancestor"))
    allow(workspace).to receive(:ensure_commits_present!).with([ "validated-sha" ]).and_return([ "validated-sha" ])
    allow(git).to receive(:run)
      .with("cat-file", "-e", "validated-sha^{commit}", chdir: path.to_s)
      .and_raise(GitRunner::GitError.new([ "cat-file" ], 128, "not a valid object"))
    expect(PullRequestOpener).not_to receive(:new)

    expect {
      handler.call
    }.to raise_error(
      Steps::Base::StepFailed,
      /validated implementation head is not available to publish from; validated_head=validated-sha, publication_head=publication-sha/
    )
    expect(workflow.reload.artifact("no_pr_reason")).to be_nil
    expect(job.reload).not_to be_closed
  end

  it "opens the PR against the effective base and records its local link" do
    pr_open_run = Run.create!(
      job: job,
      step: pr_open_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    workspace = prepared_step_workspace(workflow, setup: true, branch_name: "syrus/issue-42-#{job.id}", base_ref: "origin/main")
    client = GithubClient.new(user: user, access_token: "tok")

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:push_branch)
    allow(handler).to receive(:close_empty_new_publication_branch!).and_return(false)
    allow(handler).to receive(:pr_title_and_body).and_return([ "T", "B" ])
    allow(GithubClient).to receive(:for).with(repository: repository, user: job.user).and_return(client)
    allow(GithubClient).to receive(:for_authorship).with(repository: repository, job: job).and_return(client)
    stub_new_pr(client, 99)

    handler.call

    expect(client).to have_received(:create_pull_request).with(repository.slug,
      head: "#{repository.owner}:syrus/issue-42-#{job.id}",
      title: "T",
      body: "B",
      base: "main"
    )
    expect(client).to have_received(:head_ahead_of_base?).with(repository.slug, "main", "#{repository.owner}:#{workspace.branch_name}")

    expect(job.reload.pr_number).to eq(99)
    expect(job.reload.pr_repository_id).to eq(repository.id)

    link = job.pr_links.sole
    expect(link.role).to eq(JobPrLink::ROLE_LOCAL)
    expect(link.pr_number).to eq(99)
    expect(link.source_repository_id).to eq(repository.id)
    expect(link.source_ref).to eq("syrus/issue-42-#{job.id}")
    expect(link.target_repository_id).to eq(repository.id)
    expect(link.target_ref).to eq("main")
  end

  it "falls back to the effective base when a derived PR base branch was deleted" do
    workflow.set_artifact!(RebaseTarget::BASE_BRANCH_ARTIFACT, "syrus/parent-branch")
    pr_open_run = Run.create!(
      job: job,
      step: pr_open_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    path = Pathname.new("/tmp/syrus-pr-open-spec")
    workspace = prepared_step_workspace(workflow, path: path)
    git = instance_double(GitRunner)
    missing_branch = GitRunner::GitError.new(
      [ "fetch" ],
      128,
      "unavailable", kind: :ref_missing
    )

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:authenticated_git).and_yield("https://push.example/repo.git")
    expect(git).to receive(:run).with(
      "fetch",
      "https://push.example/repo.git",
      "+refs/heads/syrus/parent-branch:refs/remotes/origin/syrus/parent-branch",
      chdir: path.to_s
    ).and_raise(missing_branch)
    expect(git).to receive(:run).with(
      "fetch",
      "https://push.example/repo.git",
      "+refs/heads/main:refs/remotes/origin/main",
      chdir: path.to_s
    ).and_return("")

    allow(handler).to receive(:push_branch).and_return(:pushed)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(git).to receive(:run).with("rev-parse", "HEAD", any_args).and_return("published")
    allow(git).to receive(:run).with("diff", "--name-only", "refs/remotes/origin/main...HEAD", any_args) { throw :compared }

    expect { handler.call }.to throw_symbol(:compared)
    expect(workflow.reload.artifact(RebaseTarget::BASE_BRANCH_ARTIFACT)).to eq("main")
  end

  it "does not fall back when the configured effective base branch is missing" do
    job.update!(target_branch: "release/missing")
    pr_open_run = Run.create!(
      job: job,
      step: pr_open_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    path = Pathname.new("/tmp/syrus-pr-open-spec")
    git = instance_double(GitRunner)
    missing_branch = GitRunner::GitError.new(
      [ "fetch" ],
      128,
      "fatal: couldn't find remote ref refs/heads/release/missing", kind: :ref_missing
    )

    allow(handler).to receive(:workspace).and_return(prepared_step_workspace(workflow, path: path))
    allow(handler).to receive(:authenticated_git).and_yield("https://push.example/repo.git")
    allow(git).to receive(:run).and_raise(missing_branch)

    allow(handler).to receive(:push_branch).and_return(:pushed)
    allow(handler).to receive(:streaming_git).and_return(git)
    expect { handler.call }.to raise_error(missing_branch)
    expect(workflow.reload.artifact(RebaseTarget::BASE_BRANCH_ARTIFACT)).to be_nil
  end

  # Regression: "remote ref" wording alone no longer means the ref is missing.
  # Only the structured :ref_missing diagnosis (ls-remote --exit-code) does.
  it "does not treat a fetch failure that merely mentions a missing remote ref as a missing branch" do
    pr_open_run = Run.create!(job: job, step: pr_open_step, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
    handler = described_class.new(pr_open_run)
    error = GitRunner::GitError.new([ "fetch" ], 128, "remote: hook: fatal: couldn't find remote ref refs/heads/x")

    workflow.set_artifact!(RebaseTarget::BASE_BRANCH_ARTIFACT, "syrus/derived")
    git = GitRunner.new
    allow(handler).to receive(:workspace).and_return(prepared_step_workspace(workflow))
    allow(handler).to receive(:push_branch).and_return(:pushed)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(handler).to receive(:authenticated_git).and_yield("https://push.example/repo.git")
    allow(git).to receive(:run).and_raise(error)

    expect { handler.call }.to raise_error(error)
    expect(workflow.reload.artifact(RebaseTarget::BASE_BRANCH_ARTIFACT)).to eq("syrus/derived")
  end

  context "when the Job is a fork contributing directly to its in-instance upstream" do
    let(:repo_owner) { user }
    let(:upstream) { Factories.repository(user: repo_owner, owner: "upstream-org", name: "project", default_branch: "main") }
    let(:repository) do
      Factories.repository(user: repo_owner, owner: "fork-user", name: "project", default_branch: "main", upstream_repository: upstream)
    end
    let(:job) { Factories.job_with_run(repository: repository, issue_number: 42) }

    it "additively writes a role: local JobPrLink alongside pr_number/pr_repository_id" do
      pr_open_run = Run.create!(
        job: job,
        step: pr_open_step,
        trigger_kind: workflow.trigger_kind,
        agent_provider: workflow.agent_provider
      )
      handler = described_class.new(pr_open_run)
      workspace = prepared_step_workspace(workflow, setup: true, branch_name: "syrus/issue-42-#{job.id}", base_ref: "origin/main")
      client = GithubClient.new(user: user, access_token: "tok")

      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:push_branch)
      allow(handler).to receive(:close_empty_new_publication_branch!).and_return(false)
      allow(handler).to receive(:pr_title_and_body).and_return([ "T", "B" ])
      allow(GithubClient).to receive(:for).and_return(client)
      stub_new_pr(client, 55)

      handler.call

      expect(job.reload.pr_number).to eq(55)
      expect(job.reload.pr_repository_id).to eq(upstream.id)

      link = job.pr_links.sole
      expect(link.role).to eq(JobPrLink::ROLE_LOCAL)
      expect(link.pr_number).to eq(55)
      expect(link.source_repository_id).to eq(repository.id)
      expect(link.target_repository_id).to eq(upstream.id)
    end
  end

  it "uses the Job's target_branch override for pr_base_branch even when the Job is otherwise stacked" do
    parent = Factories.job_record(user: user, repository: repository, issue_number: 40, state: "queued", branch_name: "syrus/issue-40", pr_number: 40)
    JobDependency.create!(job: job, depends_on_job: parent, source: "manual", created_by_user: user)
    job.update!(target_branch: "release/4.2")

    pr_open_run = Run.create!(
      job: job,
      step: pr_open_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    workspace = prepared_step_workspace(workflow, setup: true, branch_name: "syrus/issue-42-#{job.id}", base_ref: "origin/main")
    client = GithubClient.new(user: user, access_token: "tok")

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:push_branch)
    allow(handler).to receive(:close_empty_new_publication_branch!).and_return(false)
    allow(handler).to receive(:pr_title_and_body).and_return([ "T", "B" ])
    allow(GithubClient).to receive(:for).with(repository: repository, user: job.user).and_return(client)
    allow(GithubClient).to receive(:for_authorship).with(repository: repository, job: job).and_return(client)
    stub_new_pr(client, 99)

    handler.call

    expect(client).to have_received(:create_pull_request).with(repository.slug,
      head: "#{repository.owner}:syrus/issue-42-#{job.id}",
      title: "T",
      body: "B",
      base: "release/4.2"
    )
    expect(client).to have_received(:head_ahead_of_base?).with(repository.slug, "release/4.2", "#{repository.owner}:#{workspace.branch_name}")

    expect(job.reload.pr_number).to eq(99)
  end

  context "when the Job has a cross-fork target_repository (fork review mode)" do
    let(:upstream) { Factories.repository(user: user, owner: "upstream-org", name: "widgets") }
    let(:fork_job) do
      j = Factories.job_with_run(repository: repository, issue_number: 55, target_repository: upstream)
      j.update!(state: "running")
      j
    end
    let(:fork_workflow) { Workflow.create!(job: fork_job, trigger_kind: "initial", agent_provider: "claude") }
    let!(:fork_implement_step) { Step.create!(workflow: fork_workflow, kind: "implement", position: 0) }
    let!(:fork_pr_open_step) { Step.create!(workflow: fork_workflow, kind: "pr_open", position: 1) }

    it "opens a fork review PR on the fork (not the upstream) and saves fork_review_pr_number" do
      fork_run = Run.create!(
        job: fork_job,
        step: fork_pr_open_step,
        trigger_kind: fork_workflow.trigger_kind,
        agent_provider: fork_workflow.agent_provider
      )
      handler = described_class.new(fork_run)
      workspace = prepared_step_workspace(workflow, setup: true, branch_name: "syrus/issue-55-#{fork_job.id}", base_ref: "origin/main")
      fork_client = GithubClient.new(user: user, access_token: "fork-tok")

      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:push_branch)
      allow(handler).to receive(:close_empty_new_publication_branch!).and_return(false)
      allow(handler).to receive(:pr_title_and_body).and_return([ "Add greeting", "Body text" ])
      allow(GithubClient).to receive(:for).with(repository: repository, user: fork_job.user).and_return(fork_client)
      stub_new_pr(fork_client, 201)

      handler.call

      expect(fork_client).to have_received(:create_pull_request).with(repository.slug,
        head: "#{repository.owner}:syrus/issue-55-#{fork_job.id}",
        title: "[Review] Add greeting — approve to send to upstream-org/#{upstream.name}",
        body: a_string_including("Staging review", "upstream-org/#{upstream.name}", "Body text"),
        base: repository.default_branch
      )
      expect(fork_client).to have_received(:head_ahead_of_base?).with(repository.slug, repository.default_branch, "#{repository.owner}:#{workspace.branch_name}")

      fork_job.reload
      expect(fork_job.fork_review_pr_number).to eq(201)
      expect(fork_job.pr_number).to be_nil
      expect(fork_job.pr_repository_id).to be_nil
      expect(fork_job.state).to eq("implemented")
    end

    it "is idempotent when the fork review PR already exists" do
      fork_job.update!(fork_review_pr_number: 99)
      fork_run = Run.create!(
        job: fork_job,
        step: fork_pr_open_step,
        trigger_kind: fork_workflow.trigger_kind,
        agent_provider: fork_workflow.agent_provider
      )
      handler = described_class.new(fork_run)
      workspace = prepared_step_workspace(workflow, setup: true, branch_name: "syrus/issue-55-#{fork_job.id}", base_ref: "origin/main")
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:push_branch)
      expect(PullRequestOpener).not_to receive(:new)
      expect(handler).not_to receive(:close_empty_new_publication_branch!)

      handler.call

      expect(fork_job.reload.fork_review_pr_number).to eq(99)
      expect(fork_job.reload.state).to eq("implemented")
    end
  end

  it "fails clearly when an existing PR branch moved before push" do
    job.update!(state: "running", pr_number: 77)
    pr_open_run = Run.create!(
      job: job,
      step: pr_open_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    path = Pathname.new("/tmp/syrus-pr-open-spec")
    workspace = prepared_step_workspace(workflow, branch_name: "syrus/issue-42-#{job.id}", path: path, base_ref: "origin/main")
    client = GithubClient.new(user: user, access_token: "token")
    git = instance_double(GitRunner)
    push_url = repository.authenticated_push_url("token")

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:for).with(repository: repository, user: job.user).and_return(client)
    allow(git).to receive(:run).with(
      "fetch",
      push_url,
      "+refs/heads/syrus/issue-42-#{job.id}:refs/remotes/origin/syrus/issue-42-#{job.id}",
      chdir: path.to_s
    ).and_return("")
    allow(git).to receive(:run)
      .with("rev-parse", "refs/remotes/origin/syrus/issue-42-#{job.id}", chdir: path.to_s)
      .and_return("remote-sha\n")
    allow(git).to receive(:run)
      .with("rev-parse", "HEAD", chdir: path.to_s)
      .and_return("local-sha\n")
    allow(git).to receive(:run)
      .with("merge-base", "--is-ancestor", "remote-sha", "HEAD", chdir: path.to_s)
      .and_raise(GitRunner::GitError.new([ "merge-base" ], 1, "not ancestor"))
    # Recording a divergence also summarizes both sides; that is covered by its
    # own examples below, so keep this one focused on the artifact itself.
    allow(git).to receive(:run).with("log", any_args).and_return("")
    allow(git).to receive(:run).with("diff", any_args).and_return("")
    allow(RunCheckpointPublisher).to receive(:publish!)

    expect {
      handler.call
    }.to raise_error(Steps::PrOpen::BranchDiverged)

    artifact = workflow.reload.artifact("branch_divergence")
    expect(artifact).to include(
      "branch" => "syrus/issue-42-#{job.id}",
      "remote_sha" => "remote-sha",
      "local_sha" => "local-sha",
      "message" => "remote PR branch moved before push"
    )
    expect(pr_open_run.reload.head_sha).to eq("local-sha")
    expect(RunCheckpointPublisher).to have_received(:publish!).with(
      run: pr_open_run,
      workspace: workspace,
      log: anything
    )
    expect(git).not_to have_received(:run).with("push", anything, anything, chdir: anything)
  end

  describe "an implementation retry publishing over an existing PR branch" do
    let(:remote_sha) { "a" * 40 }
    let(:local_sha) { "b" * 40 }
    let(:branch) { "syrus/issue-42-#{job.id}" }
    let(:path) { Pathname.new("/tmp/syrus-pr-open-spec") }
    let(:git) { instance_double(GitRunner) }
    let(:push_url) { repository.authenticated_push_url("token") }
    let(:pr_open_run) { Run.create!(job: job, step: pr_open_step, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider) }
    let(:handler) { described_class.new(pr_open_run) }

    before do
      job.update!(state: "running", pr_number: 77)
      workflow.set_artifact!("implementation_retry", true)
      workspace = prepared_step_workspace(workflow, branch_name: branch, path: path, base_ref: "origin/main")
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(handler).to receive(:persist_pushed_all_changes_version!)
      allow(GithubClient).to receive(:for).and_return(GithubClient.new(user: user, access_token: "token"))
      allow(git).to receive(:run).with("fetch", push_url, "+refs/heads/#{branch}:refs/remotes/origin/#{branch}", chdir: path.to_s).and_return("")
      allow(git).to receive(:run).with("rev-parse", "refs/remotes/origin/#{branch}", chdir: path.to_s).and_return("#{remote_sha}\n")
      allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: path.to_s).and_return("#{local_sha}\n")
      allow(git).to receive(:run).with("merge-base", "--is-ancestor", remote_sha, "HEAD", chdir: path.to_s)
        .and_raise(GitRunner::GitError.new([ "merge-base" ], 1, "not ancestor"))
      allow(git).to receive(:run).with("log", any_args).and_return("")
      allow(git).to receive(:run).with("diff", any_args).and_return("")
      allow(git).to receive(:run).with("push", any_args).and_return("")
      allow(RunCheckpointPublisher).to receive(:publish!)
    end

    # Regression: a retry rebuilt the work from the base, the branch still held
    # Syrus's own previous attempt as a parent stack rebase had rewritten it,
    # and pr_open called that "the PR branch changed" and asked the operator to
    # choose -- leaving the Job implemented with a failed publication.
    it "replaces a branch head Syrus itself published" do
      BranchPublication.record!(branch_name: branch, sha: remote_sha)

      handler.call

      expect(job.reload.state).to eq("implemented")

      expect(git).to have_received(:run).with(
        "push", "--force-with-lease=refs/heads/#{branch}:#{remote_sha}", push_url, "HEAD:refs/heads/#{branch}", chdir: path.to_s
      ).once
      expect(workflow.reload.artifact("branch_divergence")).to be_nil
      expect(workflow.artifact("pr_open_replaced_own_publication")).to include("remote_sha" => remote_sha, "local_sha" => local_sha)
    end

    it "still asks when the branch head is a commit Syrus never published" do
      expect { handler.call }.to raise_error(Steps::PrOpen::BranchDiverged)

      expect(git).not_to have_received(:run).with("push", any_args)
      expect(workflow.reload.artifact("branch_divergence")).to include("remote_sha" => remote_sha)
    end

    it "still asks for a non-retry workflow even over Syrus's own publication" do
      BranchPublication.record!(branch_name: branch, sha: remote_sha)
      workflow.set_artifact!("implementation_retry", nil)

      expect { handler.call }.to raise_error(Steps::PrOpen::BranchDiverged)
    end
  end

  it "does not fail pr_open when stack footer refresh hits a transient GitHub server error" do
    parent = Factories.job_with_run(repository: repository, issue_number: 41)
    parent.update!(pr_number: 76)
    job.update!(parent_job: parent, pr_number: 77)
    pr_open_run = Run.create!(
      job: job,
      step: pr_open_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    client = GithubClient.new(user: user, access_token: "ghp_test")
    error = Octokit::BadGateway.new(status: 502, body: { message: "Bad Gateway" })

    allow(GithubClient).to receive(:for).and_return(client)
    allow(client).to receive(:pull_request).and_raise(error)

    job.update!(state: "running")
    allow(handler).to receive(:workspace).and_return(prepared_step_workspace(workflow))
    allow(handler).to receive(:push_branch).and_return(:pushed)
    allow(handler).to receive(:pr_base_branch).and_return("main")

    handler.call

    expect(client).to have_received(:pull_request).at_least(:once)
    expect(job.reload.state).to eq("implemented")
  end

  # `summarize` amends the implement commit to the agent-authored message, so by
  # the time pr_open runs the validated SHA has been replaced by an equivalent
  # commit. Treating that as "the implementation is missing" reset the branch to
  # the pre-amend commit and discarded the amend -- every PR got the templated
  # "Implement: JOB-N" subject, and main went red on it.
  it "does not restore over work a later step rewrote" do
    job.update!(state: "running", kind: "direct", issue_number: nil, pr_number: nil)
    implement_run = Run.create!(
      job: job, step: implement_step, trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider, state: "succeeded", head_sha: "pre-amend-sha"
    )
    RunCheckpoint.create!(
      run: implement_run, workflow: workflow, step: implement_step, job: job,
      repository: repository, user: job.user, step_kind: implement_step.kind,
      commit_sha: "pre-amend-sha", remote_ref: "refs/syrus/checkpoints/runs/#{implement_run.id}",
      status: "published", published_at: Time.current
    )
    pr_open_run = Run.create!(
      job: job, step: pr_open_step, trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    path = Pathname.new("/tmp/syrus-pr-open-spec")
    allow(handler).to receive(:workspace).and_return(
      prepared_step_workspace(workflow, setup: true, branch_name: "syrus/direct-#{job.id}", path: path, base_ref: "origin/main")
    )
    # The amend rewrote the commit, so the validated SHA is genuinely absent...
    allow(handler).to receive(:workspace_contains_sha?).and_return(false)
    # ...but the branch still holds the amended commit.
    git = instance_double(GitRunner)
    allow(GitRunner).to receive(:new).and_return(git)
    allow(git).to receive(:run)
      .with("rev-list", "--count", "origin/main..refs/heads/syrus/direct-#{job.id}", chdir: path.to_s)
      .and_return("1\n")
    expect(handler).not_to receive(:checkout_workflow_branch_at!)
    expect(handler).not_to receive(:checkout_workflow_branch!)

    allow(handler).to receive(:push_branch) { throw :ready_to_publish }
    allow(handler).to receive(:recover_validated_head_dropped_from_publication!)
    expect { handler.call }.to throw_symbol(:ready_to_publish)
  end

  # The worker-hop case the restore exists for: a fresh clone off the base has
  # nothing of its own, so restoring is the only way the work survives.
  it "still restores when the branch has nothing ahead of base" do
    job.update!(state: "running", kind: "direct", issue_number: nil, pr_number: nil)
    implement_run = Run.create!(
      job: job, step: implement_step, trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider, state: "succeeded", head_sha: "validated-sha"
    )
    RunCheckpoint.create!(
      run: implement_run, workflow: workflow, step: implement_step, job: job,
      repository: repository, user: job.user, step_kind: implement_step.kind,
      commit_sha: "validated-sha", remote_ref: "refs/syrus/checkpoints/runs/#{implement_run.id}",
      status: "published", published_at: Time.current
    )
    pr_open_run = Run.create!(
      job: job, step: pr_open_step, trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    path = Pathname.new("/tmp/syrus-pr-open-spec")
    allow(handler).to receive(:workspace).and_return(
      prepared_step_workspace(workflow, setup: true, branch_name: "syrus/direct-#{job.id}", path: path, base_ref: "origin/main")
    )
    allow(handler).to receive(:workspace_contains_sha?).and_return(false)
    allow(handler).to receive(:workflow_branch_contains_sha?).and_return(false)
    git = instance_double(GitRunner)
    allow(GitRunner).to receive(:new).and_return(git)
    allow(git).to receive(:run)
      .with("rev-list", "--count", "origin/main..refs/heads/syrus/direct-#{job.id}", chdir: path.to_s)
      .and_return("0\n")
    allow(git).to receive(:run).with("rev-parse", "FETCH_HEAD", chdir: path.to_s).and_return("validated-sha\n")
    streaming = instance_double(GitRunner)
    allow(handler).to receive(:streaming_git).and_return(streaming)
    allow(streaming).to receive(:run)
    allow(handler).to receive(:authenticated_git).and_yield("https://example.invalid/repo.git")
    expect(handler).to receive(:checkout_workflow_branch_at!).with("validated-sha")

    allow(handler).to receive(:push_branch) { throw :ready_to_publish }
    allow(handler).to receive(:recover_validated_head_dropped_from_publication!)
    expect { handler.call }.to throw_symbol(:ready_to_publish)
  end

  describe "an existing PR branch that moved before push" do
    let(:remote_sha) { "a" * 40 }
    let(:local_sha) { "b" * 40 }
    let(:branch) { "syrus/issue-42-#{job.id}" }
    let(:path) { Pathname.new("/tmp/syrus-pr-open-spec") }
    let(:git) { instance_double(GitRunner) }
    let(:push_url) { repository.authenticated_push_url("token") }
    let(:pr_open_run) { Run.create!(job: job, step: pr_open_step, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider) }
    let(:handler) { described_class.new(pr_open_run) }

    before do
      job.update!(state: "running", pr_number: 77)
      workspace = prepared_step_workspace(workflow, branch_name: branch, path: path, base_ref: "origin/main")
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(handler).to receive(:persist_pushed_all_changes_version!)
      allow(GithubClient).to receive(:for).and_return(GithubClient.new(user: user, access_token: "token"))
      allow(git).to receive(:run).with("fetch", push_url, "+refs/heads/#{branch}:refs/remotes/origin/#{branch}", chdir: path.to_s).and_return("")
      allow(git).to receive(:run).with("rev-parse", "refs/remotes/origin/#{branch}", chdir: path.to_s).and_return("#{remote_sha}\n")
      allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: path.to_s).and_return("#{local_sha}\n")
      allow(git).to receive(:run).with("reset", "--hard", remote_sha, chdir: path.to_s).and_return("")
      allow(git).to receive(:run).with("push", any_args).and_return("")
      allow(git).to receive(:run).with("log", any_args).and_return("")
      allow(git).to receive(:run).with("diff", any_args).and_return("")
      allow(RunCheckpointPublisher).to receive(:publish!)
    end

    def classify_as(relation, outcome)
      allow(BranchTruth).to receive(:classify).and_return(
        branch_truth_result(relation, outcome, remote_sha: remote_sha, local_sha: local_sha)
      )
    end

    # Regression: an Epic-wide stack rebase rewrote the PR branch onto the
    # moved parent while this workflow held the pre-rebase output. The remote
    # carried every one of the workflow's patches, yet pr_open failed with
    # "PR branch changed before Syrus could push".
    it "adopts a remote that holds the same patches on the fresher base" do
      classify_as(:equivalent, :adopt_remote)

      handler.call

      expect(job.reload.state).to eq("implemented")

      expect(git).to have_received(:run).with("reset", "--hard", remote_sha, chdir: path.to_s)
      expect(git).not_to have_received(:run).with("push", any_args)
      expect(workflow.reload.artifact("branch_divergence")).to be_nil
      expect(workflow.artifact(BranchTruth::ADOPTED_ARTIFACT)).to include("relation" => "equivalent", "context" => "existing PR branch")
    end

    it "adopts a remote someone advanced on top of the workflow's output" do
      classify_as(:remote_ahead, :adopt_remote)

      handler.call

      expect(job.reload.state).to eq("implemented")
      expect(git).not_to have_received(:run).with("push", any_args)
      expect(workflow.reload.artifact("branch_divergence")).to be_nil
    end

    it "replaces, under a lease, a remote whose every patch the workflow already carries" do
      classify_as(:local_contains_remote, :publish)

      handler.call

      expect(job.reload.state).to eq("implemented")

      expect(git).to have_received(:run).with(
        "push", "--force-with-lease=refs/heads/#{branch}:#{remote_sha}", push_url, "HEAD:refs/heads/#{branch}", chdir: path.to_s
      ).once
      expect(workflow.reload.artifact("branch_divergence")).to be_nil
      expect(workflow.artifact("pr_open_published_over_remote")).to include("relation" => "local_contains_remote")
    end

    it "does not overwrite a remote that was rebased onto a fresher base, and names the recovery" do
      classify_as(:local_contains_remote, :rebase_onto_remote)

      expect { handler.call }.to raise_error(described_class::BranchDiverged)

      expect(git).not_to have_received(:run).with("push", any_args)
      expect(workflow.reload.artifact("branch_divergence")).to include(
        "remote_sha" => remote_sha,
        "recommended_recovery" => "retry_from_current_pr_branch",
        "branch_truth" => include("relation" => "local_contains_remote", "outcome" => "rebase_onto_remote")
      )
    end
  end

  # Choosing between these two branches is destructive and irreversible, and the
  # operator usually faces the choice hours later on a worker that no longer has
  # the workspace. Capture what each side holds while both are still readable,
  # or the banner can only ever show two SHAs .
  it "records what replacing the branch would discard and publish" do
    job.update!(state: "running", pr_number: 77)
    pr_open_run = Run.create!(
      job: job, step: pr_open_step, trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    path = Pathname.new("/tmp/syrus-pr-open-spec")
    branch = "syrus/issue-42-#{job.id}"
    workspace = prepared_step_workspace(workflow, branch_name: branch, path: path, base_ref: "origin/main")
    client = GithubClient.new(user: user, access_token: "token")
    git = instance_double(GitRunner)
    push_url = repository.authenticated_push_url("token")

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:for).with(repository: repository, user: job.user).and_return(client)
    allow(git).to receive(:run).with("fetch", push_url, "+refs/heads/#{branch}:refs/remotes/origin/#{branch}", chdir: path.to_s).and_return("")
    allow(git).to receive(:run).with("rev-parse", "refs/remotes/origin/#{branch}", chdir: path.to_s).and_return("remote-sha\n")
    allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: path.to_s).and_return("local-sha\n")
    allow(git).to receive(:run).with("merge-base", "--is-ancestor", "remote-sha", "HEAD", chdir: path.to_s)
      .and_raise(GitRunner::GitError.new([ "merge-base" ], 1, "not ancestor"))
    allow(git).to receive(:run)
      .with("log", "--no-merges", "--format=%h\x1f%an\x1f%aI\x1f%s", "-n", "11", "local-sha..remote-sha", chdir: path.to_s)
      .and_return("abc1234\x1fReviewer\x1f2026-09-07T10:00:00Z\x1fHand-edit on the PR branch\n")
    allow(git).to receive(:run)
      .with("log", "--no-merges", "--format=%h\x1f%an\x1f%aI\x1f%s", "-n", "11", "origin/main..local-sha", chdir: path.to_s)
      .and_return("def5678\x1fSyrus\x1f2026-09-07T03:00:00Z\x1fImplement the thing\n")
    allow(git).to receive(:run)
      .with("diff", "--name-only", "local-sha...remote-sha", chdir: path.to_s)
      .and_return("app/models/widget.rb\n")

    expect { handler.call }.to raise_error(Steps::PrOpen::BranchDiverged)

    comparison = workflow.reload.artifact("branch_divergence")["comparison"]
    expect(comparison["discarded"]["commits"].first).to include(
      "sha" => "abc1234", "author" => "Reviewer", "subject" => "Hand-edit on the PR branch"
    )
    expect(comparison["discarded"]["truncated"]).to be(false)
    expect(comparison["published"]["commits"].first).to include("subject" => "Implement the thing")
    expect(comparison["published_base_ref"]).to eq("origin/main")
    expect(comparison["discarded_files"]["files"]).to eq([ "app/models/widget.rb" ])
  end

  it "does not present rebased base commits as workflow output in divergence diagnostics" do
    job.update!(state: "running", pr_number: 77)
    pr_open_run = Run.create!(
      job: job, step: pr_open_step, trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    path = Pathname.new("/tmp/syrus-pr-open-spec")
    branch = "syrus/issue-42-#{job.id}"
    workspace = prepared_step_workspace(workflow, branch_name: branch, path: path, base_ref: "origin/main")
    client = GithubClient.new(user: user, access_token: "token")
    git = instance_double(GitRunner)
    push_url = repository.authenticated_push_url("token")

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:for).with(repository: repository, user: job.user).and_return(client)
    allow(git).to receive(:run).with("fetch", push_url, "+refs/heads/#{branch}:refs/remotes/origin/#{branch}", chdir: path.to_s).and_return("")
    allow(git).to receive(:run).with("rev-parse", "refs/remotes/origin/#{branch}", chdir: path.to_s).and_return("remote-sha\n")
    allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: path.to_s).and_return("local-sha\n")
    allow(git).to receive(:run).with("merge-base", "--is-ancestor", "remote-sha", "HEAD", chdir: path.to_s)
      .and_raise(GitRunner::GitError.new([ "merge-base" ], 1, "not ancestor"))
    allow(git).to receive(:run)
      .with("log", "--no-merges", "--format=%h\x1f%an\x1f%aI\x1f%s", "-n", "11", "local-sha..remote-sha", chdir: path.to_s)
      .and_return("abc1234\x1fReviewer\x1f2026-09-07T10:00:00Z\x1fHand-edit on the PR branch\n")
    allow(git).to receive(:run)
      .with("log", "--no-merges", "--format=%h\x1f%an\x1f%aI\x1f%s", "-n", "11", "origin/main..local-sha", chdir: path.to_s)
      .and_return("def5678\x1fSyrus\x1f2026-09-07T03:00:00Z\x1fOnly the workflow commit\n")
    allow(git).to receive(:run)
      .with("diff", "--name-only", "local-sha...remote-sha", chdir: path.to_s)
      .and_return("app/models/widget.rb\n")

    expect { handler.call }.to raise_error(Steps::PrOpen::BranchDiverged)

    comparison = workflow.reload.artifact("branch_divergence")["comparison"]
    expect(comparison["published"]["commits"].map { |commit| commit["subject"] }).to eq([ "Only the workflow commit" ])
    expect(comparison["published_base_ref"]).to eq("origin/main")
  end

  # The comparison is a nicety; losing it must never turn a recoverable
  # divergence into an unrecoverable step crash.
  it "still records the divergence when the comparison cannot be computed" do
    job.update!(state: "running", pr_number: 77)
    pr_open_run = Run.create!(
      job: job, step: pr_open_step, trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    path = Pathname.new("/tmp/syrus-pr-open-spec")
    branch = "syrus/issue-42-#{job.id}"
    workspace = prepared_step_workspace(workflow, branch_name: branch, path: path, base_ref: "origin/main")
    client = GithubClient.new(user: user, access_token: "token")
    git = instance_double(GitRunner)
    push_url = repository.authenticated_push_url("token")

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:for).with(repository: repository, user: job.user).and_return(client)
    allow(git).to receive(:run).with("fetch", push_url, "+refs/heads/#{branch}:refs/remotes/origin/#{branch}", chdir: path.to_s).and_return("")
    allow(git).to receive(:run).with("rev-parse", "refs/remotes/origin/#{branch}", chdir: path.to_s).and_return("remote-sha\n")
    allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: path.to_s).and_return("local-sha\n")
    allow(git).to receive(:run).with("merge-base", "--is-ancestor", "remote-sha", "HEAD", chdir: path.to_s)
      .and_raise(GitRunner::GitError.new([ "merge-base" ], 1, "not ancestor"))
    allow(git).to receive(:run).with("log", any_args).and_raise(GitRunner::GitError.new([ "log" ], 128, "bad object"))
    allow(git).to receive(:run).with("diff", any_args).and_raise(GitRunner::GitError.new([ "diff" ], 128, "bad object"))

    expect { handler.call }.to raise_error(Steps::PrOpen::BranchDiverged)

    artifact = workflow.reload.artifact("branch_divergence")
    expect(artifact).to include("remote_sha" => "remote-sha", "local_sha" => "local-sha")
    # What matters is that no commit data is *claimed* when it could not be
    # computed -- the banner must not imply it knows what replacing would
    # discard. The hash itself may still carry fields that need no git (the
    # published base ref), and the UI parser treats a comparison with no commit
    # lists as absent.
    comparison = artifact["comparison"] || {}
    expect(comparison["discarded"]).to be_nil
    expect(comparison["published"]).to be_nil
    expect(comparison["discarded_files"]).to be_nil
  end

  it "cancels an older retry pr_open when a newer workflow already published the PR branch" do
    job.update!(state: "running", pr_number: 77, branch_name: "syrus/issue-42-#{job.id}")
    newer = Workflow.create!(job: job, trigger_kind: "retry", agent_provider: workflow.agent_provider)
    newer.update!(state: "succeeded", artifacts: { "publication_branch" => "syrus/issue-42-#{job.id}" })
    pr_open_run = Run.create!(
      job: job,
      step: pr_open_step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
    handler = described_class.new(pr_open_run)
    path = Pathname.new("/tmp/syrus-pr-open-spec")
    workspace = prepared_step_workspace(workflow, branch_name: "syrus/issue-42-#{job.id}", path: path, base_ref: "origin/main")
    client = GithubClient.new(user: user, access_token: "token")
    git = instance_double(GitRunner)
    push_url = repository.authenticated_push_url("token")

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:for).with(repository: repository, user: job.user).and_return(client)
    allow(git).to receive(:run).with(
      "fetch",
      push_url,
      "+refs/heads/syrus/issue-42-#{job.id}:refs/remotes/origin/syrus/issue-42-#{job.id}",
      chdir: path.to_s
    ).and_return("")
    allow(git).to receive(:run)
      .with("rev-parse", "refs/remotes/origin/syrus/issue-42-#{job.id}", chdir: path.to_s)
      .and_return("remote-sha\n")
    allow(git).to receive(:run)
      .with("rev-parse", "HEAD", chdir: path.to_s)
      .and_return("local-sha\n")
    allow(git).to receive(:run)
      .with("merge-base", "--is-ancestor", "remote-sha", "HEAD", chdir: path.to_s)
      .and_raise(GitRunner::GitError.new([ "merge-base" ], 1, "not ancestor"))

    handler.call

    expect(workflow.reload).to be_cancelled
    expect(workflow.artifact("retry_cancelled_reason")).to eq("superseded")
    expect(workflow.artifact("superseded_publication")).to include(
      "branch" => "syrus/issue-42-#{job.id}",
      "remote_sha" => "remote-sha",
      "local_sha" => "local-sha"
    )
    expect(workflow.artifact("branch_divergence")).to be_nil
    expect(git).not_to have_received(:run).with("push", anything, anything, chdir: anything)
  end

  context "for coding handoff workflows" do
    let(:workflow) do
      Workflow.create!(
        job: job,
        trigger_kind: "coding_handoff",
        agent_provider: workflow_provider,
        artifacts: {
          "coding_handoff" => {
            "handoff_branch" => "syrus/chat-1-handoff-99",
            "head_sha" => "expected-sha"
          },
          "pr_title" => "Captured title",
          "pr_body" => "Captured body",
          "test_plan" => { "steps" => [], "notes" => nil }
        }
      )
    end

    it "refuses to open a PR when the checkout does not include the captured handoff commit" do
      pr_open_run = Run.create!(
        job: job,
        step: pr_open_step,
        trigger_kind: workflow.trigger_kind,
        agent_provider: workflow.agent_provider
      )
      handler = described_class.new(pr_open_run)
      workspace = prepared_step_workspace(workflow, setup: true,
        branch_name: "syrus/chat-1-handoff-99",
        path: Pathname.new("/tmp/syrus-coding-handoff"),
        base_ref: "origin/main"
      )
      git = instance_double(GitRunner)

      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/syrus-coding-handoff").and_return("actual-sha\n")
      allow(git).to receive(:run)
        .with("merge-base", "--is-ancestor", "expected-sha", "HEAD", chdir: "/tmp/syrus-coding-handoff")
        .and_raise(GitRunner::GitError.new([ "merge-base" ], 1, "not ancestor"))

      expect(handler).not_to receive(:push_branch)
      expect {
        handler.call
      }.to raise_error(Steps::Base::StepFailed)
      expect(git).to have_received(:run).with("merge-base", "--is-ancestor", "expected-sha", "HEAD", any_args).at_least(:once)
      expect(job.reload.pr_number).to be_nil
    end

    it "opens a PR when background repair commits descend from the captured handoff commit" do
      pr_open_run = Run.create!(
        job: job,
        step: pr_open_step,
        trigger_kind: workflow.trigger_kind,
        agent_provider: workflow.agent_provider
      )
      handler = described_class.new(pr_open_run)
      workspace = prepared_step_workspace(workflow, setup: true,
        branch_name: "syrus/chat-1-handoff-99",
        path: Pathname.new("/tmp/syrus-coding-handoff"),
        base_ref: "origin/main"
      )
      git = instance_double(GitRunner)

      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/syrus-coding-handoff").and_return("repair-sha\n")
      allow(git).to receive(:run)
        .with("merge-base", "--is-ancestor", "expected-sha", "HEAD", chdir: "/tmp/syrus-coding-handoff")
        .and_return("")
      allow(git).to receive(:run)
        .with("diff", "--name-only", "origin/main...HEAD", chdir: "/tmp/syrus-coding-handoff")
        .and_return("app/models/job.rb\n")
      allow(handler).to receive(:push_branch)
      allow(handler).to receive(:pr_title_and_body).and_return([ "Captured title", "Captured body" ])
      allow(GithubClient).to receive(:for).and_return(GithubClient.new(user: user, access_token: "tok"))
      client = GithubClient.new(user: user, access_token: "tok")
      allow(GithubClient).to receive(:for_authorship).and_return(client)
      stub_new_pr(client, 123)

      handler.call

      expect(job.reload.pr_number).to eq(123)
    end

    it "refuses to open a PR when the captured handoff commit has no diff against base" do
      pr_open_run = Run.create!(
        job: job,
        step: pr_open_step,
        trigger_kind: workflow.trigger_kind,
        agent_provider: workflow.agent_provider
      )
      handler = described_class.new(pr_open_run)
      workspace = prepared_step_workspace(workflow, setup: true,
        branch_name: "syrus/chat-1-handoff-99",
        path: Pathname.new("/tmp/syrus-coding-handoff"),
        base_ref: "origin/main"
      )
      git = instance_double(GitRunner)

      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: "/tmp/syrus-coding-handoff").and_return("expected-sha\n")
      allow(git).to receive(:run).with("diff", "--name-only", "origin/main...HEAD", chdir: "/tmp/syrus-coding-handoff").and_return("\n")

      expect(handler).not_to receive(:push_branch)
      expect {
        handler.call
      }.to raise_error(Steps::Base::StepFailed)
      expect(git).to have_received(:run).with("diff", "--name-only", "origin/main...HEAD", any_args).at_least(:once)
      expect(job.reload.pr_number).to be_nil
    end
  end

  context "when falling back to the second-shot summarizer" do
    let(:user) { Factories.user(agent_provider: "codex", codex_api_key: "sk-test") }
    let(:workflow_provider) { "codex" }

    it "passes the active provider adapter instead of Claude credentials" do
      Run.create!(
        job: job,
        step: implement_step,
        trigger_kind: workflow.trigger_kind,
        agent_provider: "codex",
        agent_diff: "diff --git a/feature.rb b/feature.rb\n+def x = 1\n"
      )
      pr_open_run = Run.create!(
        job: job,
        step: pr_open_step,
        trigger_kind: workflow.trigger_kind,
        agent_provider: "codex"
      )
      handler = described_class.new(pr_open_run)
      allow(handler).to receive(:pr_summarizer_context)
        .and_return(Struct.new(:title, :body).new("Issue", "Body"))

      allow(handler).to receive(:workspace).and_return(prepared_step_workspace(workflow))
      allow(handler).to receive(:push_branch).and_return(:pushed)
      allow(handler).to receive(:close_empty_new_publication_branch!).and_return(false)
      allow_any_instance_of(AgentProviders::Codex).to receive(:run_once).and_return(
        AgentInvocation::Result.new(turns: 1, outcome: "success", session_id: nil, exit_status: 0, is_error: false, timed_out: false,
          final_text: { title: "Fallback title", body: "Fallback body" }.to_json)
      )
      client = GithubClient.new(user: user, access_token: "token")
      allow(GithubClient).to receive(:for_authorship).and_return(client)
      allow(client).to receive(:open_pull_request_for_head).and_return(nil)
      allow(client).to receive(:head_ahead_of_base?).and_return(true)
      allow(client).to receive(:create_pull_request) { |_, **attributes| throw :submitted, attributes }

      expect { handler.call }.to throw_symbol(:submitted, include(title: "Fallback title", body: a_string_including("Fallback body")))
    end
  end

  describe "stacked-parent freshness barrier" do
    let(:run) do
      pr_open_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind,
                                state: "running", iteration: pr_open_step.iteration)
    end
    let(:handler) { described_class.new(run) }
    let(:git) { instance_double(GitRunner) }
    let(:parent) do
      Factories.job_with_run(repository: repository, issue_number: 41).tap do |p|
        p.update!(branch_name: "syrus/issue-41", pr_number: 41)
      end
    end

    before do
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(handler).to receive(:workspace).and_return(prepared_step_workspace(workflow, path: Pathname.new("/tmp/ws"), branch_name: "syrus/issue-42"))
    end

    context "with an ordinary main-based Job" do
      it "never builds the barrier" do
        allow(handler).to receive(:pr_base_branch).and_return("main")
        allow(handler).to receive(:push_branch).and_return(:pushed)
        allow(handler).to receive(:close_empty_new_publication_branch!).and_return(true)

        handler.call

        expect(workflow.reload.artifact("stack_base_freshness")).to be_nil
        expect(workflow.artifact("awaiting_stable_base")).to be_nil
      end
    end

    context "with a Job stacked on another Job's branch" do
      before do
        job.update!(parent_job: parent)
        allow(handler).to receive(:pr_base_branch).and_return(parent.branch_name)
      end

      def simulate_parent_rebase
        live = "b" * 40
        allow(handler).to receive(:live_stack_parent_sha).and_return(live)
        allow(git).to receive(:run).and_return("")
        rebased = false
        allow(git).to receive(:run).with("merge-base", "--is-ancestor", live, "HEAD", any_args) do
          raise GitRunner::GitError.new([ "merge-base" ], 1, "") unless rebased
        end
        allow(git).to receive(:run).with("rebase", any_args) { rebased = true }
      end

      def grade_plan(graders)
        RepoGradePlan::Result.new(graders: graders, source: ".syrus.yml", note: nil, max_iterations: 1, rerun_only_failed: false)
      end

      it "records the proven base and remembers a rebase happened" do
        simulate_parent_rebase
        allow(handler).to receive(:post_rebase_validation_passed?).and_return(true)
        allow(BranchTruth).to receive(:classify).and_return(branch_truth_result(:absent, :publish, remote_sha: nil))

        allow(handler).to receive(:authenticated_git).and_yield("https://x/y")
        allow(handler).to receive(:fetch_remote_branch!).and_return(nil)
        allow(git).to receive(:run).with("push", any_args) { |*args| throw :published, args }

        push = catch(:published) { handler.call }
        expect(push).to include("--force-with-lease=refs/heads/syrus/issue-42:")
        expect(workflow.reload.artifact("stack_base_freshness")).to include("status" => "rebased", "live_sha" => "b" * 40)
      end

      it "refuses to publish and records an awaiting-stable-base condition when the parent keeps moving" do
        allow_any_instance_of(StackBaseFreshness).to receive(:ensure_fresh!).and_raise(
          StackBaseFreshness::AwaitingStableBase.new("never settled", evidence: { "live_sha" => "c" * 40 })
        )

        expect { handler.call }
          .to raise_error(described_class::AwaitingStableBase) { |e|
            expect(e.problem.code).to eq("awaiting_stable_base")
          }
        expect(workflow.reload.artifact("awaiting_stable_base")).to include("live_sha" => "c" * 40, "reason" => "awaiting_stable_base")
      end

      # It used to run every required grader of every phase serially inside
      # pr_open -- the full landing suite included, about 35 minutes per
      # attempt, repeated while a stacked parent kept moving.
      it "validates a rebased tree with the required review-phase graders only" do
        grader = ->(name, phases, required: true) {
          RepoGradePlan::Grader.new(name: name, display_name: name, command: "run-#{name}", phases: phases, description: nil,
            required: required, timeout_minutes: 5, when_files_changed: nil, junit_output: nil, failures: nil,
            base_retry: nil, deps: [], metadata: {}, capabilities: {}, resources: nil)
        }
        plan = grade_plan([
          grader.call("lint", %w[review landing ci]), grader.call("rspec-focused", %w[review]),
          grader.call("rspec", %w[landing]), grader.call("rspec-ci", %w[ci]),
          grader.call("optional-review", %w[review], required: false)
        ])
        allow(RepoGradePlan).to receive(:for).and_return(plan)
        commands = []
        allow(ProcessRunner).to receive(:new) do |command:, **|
          commands << command.last
          instance_double(ProcessRunner, run: Struct.new(:timed_out, :exit_status).new(false, 0))
        end
        allow(handler).to receive(:workspace_dependency_env).and_return({})
        allow(RepoPrepPlan).to receive(:for).and_return(RepoPrepPlan::Result.new(commands: [], source: ".syrus.yml", note: nil, error: nil))

        simulate_parent_rebase
        allow(handler).to receive(:push_branch) { throw :validated }

        expect { handler.call }.to throw_symbol(:validated)
        expect(commands).to eq(%w[run-lint run-rspec-focused])
      end

      # Regression: the rebased checkout had never installed its JavaScript
      # dependencies -- the graders that needed them ran in immutable
      # checkouts of their own -- so `npm run lint` died on "eslint: not
      # found" and a stacked job's PR could not open.
      it "prepares the workspace before validating the rebased tree" do
        lint = RepoGradePlan::Grader.new(name: "lint", display_name: "lint", command: "npm run lint", phases: %w[review],
          description: nil, required: true, timeout_minutes: 5, when_files_changed: nil, junit_output: nil, failures: nil,
          base_retry: nil, deps: [], metadata: {}, capabilities: {}, resources: nil)
        allow(RepoGradePlan).to receive(:for).and_return(grade_plan([ lint ]))
        allow(RepoPrepPlan).to receive(:for).and_return(RepoPrepPlan::Result.new(commands: [ "npm ci" ], source: ".syrus.yml", note: nil, error: nil))
        commands = []
        allow(ProcessRunner).to receive(:new) do |command:, **|
          commands << command.last
          instance_double(ProcessRunner, run: Struct.new(:timed_out, :exit_status).new(false, 0))
        end
        allow(handler).to receive(:workspace_dependency_env).and_return({})

        simulate_parent_rebase
        allow(handler).to receive(:push_branch) { throw :validated }

        expect { handler.call }.to throw_symbol(:validated)
        expect(commands).to eq([ "npm ci", "npm run lint" ])
      end

      it "fails validation without running graders when preparing the workspace fails" do
        lint = RepoGradePlan::Grader.new(name: "lint", display_name: "lint", command: "npm run lint", phases: %w[review],
          description: nil, required: true, timeout_minutes: 5, when_files_changed: nil, junit_output: nil, failures: nil,
          base_retry: nil, deps: [], metadata: {}, capabilities: {}, resources: nil)
        allow(RepoGradePlan).to receive(:for).and_return(grade_plan([ lint ]))
        allow(RepoPrepPlan).to receive(:for).and_return(RepoPrepPlan::Result.new(commands: [ "npm ci" ], source: ".syrus.yml", note: nil, error: nil))
        commands = []
        allow(ProcessRunner).to receive(:new) do |command:, **|
          commands << command.last
          instance_double(ProcessRunner, run: Struct.new(:timed_out, :exit_status).new(false, 1))
        end
        allow(handler).to receive(:workspace_dependency_env).and_return({})

        simulate_parent_rebase
        expect { handler.call }.to raise_error(described_class::StackBaseValidationFailed)
        expect(commands).to eq([ "npm ci" ])
      end

      # NY29 (decided A): a conflicting replay of the finished work onto the
      # restacked parent is not a parent that will settle on its own. Retrying
      # the same mechanical rebase only conflicts again, so it fails once,
      # non-retryably, with the failure code the agent conflict-resolution
      # branch matches on.
      it "hands a conflicting stack-base rebase to the agent branch instead of awaiting a stable base" do
        allow_any_instance_of(StackBaseFreshness).to receive(:ensure_fresh!).and_raise(
          StackBaseFreshness::RebaseConflict.new(
            "rebasing completed work onto #{parent.branch_name} (cccccccc) failed",
            evidence: { "parent_ref" => parent.branch_name, "prepared_sha" => "a" * 40, "live_sha" => "c" * 40,
                        "conflicted_files" => [ { "path" => "cli/cmd/plugin_local.go" } ] }
          )
        )

        expect { handler.call }
          .to raise_error(described_class::StackBaseRebaseConflict) { |e|
            expect(e.problem.code).to eq("stack_base_rebase_conflict")
            expect(e.problem).not_to be_retryable
          }
        expect(pr_open_step.reload.details).to include("failure_code" => "stack_base_rebase_conflict")
        expect(workflow.reload.artifact("stack_base_rebase_conflict")).to include(
          "parent_ref" => parent.branch_name, "prepared_sha" => "a" * 40, "live_sha" => "c" * 40
        )
        expect(workflow.artifact("awaiting_stable_base")).to be_nil
      end

      # Regression: a clean replay onto a parent that held still, whose
      # combined tree failed a review-phase grader, was reported as
      # awaiting_stable_base. The retry ladder replayed the same rebase onto
      # the same parent head and failed the same grader until its budget ran
      # out, leaving the Job failed with no PR. The parent is not what is
      # wrong, so the failure hands the tree to the repair branch instead.
      it "hands a replay that fails post-rebase validation to the repair branch instead of awaiting a stable base" do
        allow_any_instance_of(StackBaseFreshness).to receive(:ensure_fresh!).and_raise(
          StackBaseFreshness::ValidationFailed.new(
            "post-rebase validation failed after rebasing onto #{parent.branch_name} (cccccccc)",
            evidence: { "parent_ref" => parent.branch_name, "prepared_sha" => "a" * 40, "live_sha" => "c" * 40 }
          )
        )

        expect { handler.call }
          .to raise_error(described_class::StackBaseValidationFailed) { |e|
            expect(e.problem.code).to eq("stack_base_validation_failed")
            expect(e.problem).not_to be_retryable
          }
        expect(pr_open_step.reload.details).to include("failure_code" => "stack_base_validation_failed")
        expect(workflow.reload.artifact("stack_base_validation_failed")).to include(
          "parent_ref" => parent.branch_name, "prepared_sha" => "a" * 40, "live_sha" => "c" * 40
        )
        expect(workflow.artifact("awaiting_stable_base")).to be_nil
      end

      # The repair branch's grade loop runs exactly the graders this record
      # names (StackBaseValidationRegrade), so it must name the one that
      # failed and the ones the failure stopped before they ran.
      it "records which review graders the combined tree did not pass" do
        grader = ->(name) {
          RepoGradePlan::Grader.new(name: name, display_name: name, command: "run-#{name}", phases: %w[review], description: nil,
            required: true, timeout_minutes: 5, when_files_changed: nil, junit_output: nil, failures: nil,
            base_retry: nil, deps: [], metadata: {}, capabilities: {}, resources: nil)
        }
        allow(RepoGradePlan).to receive(:for).and_return(
          grade_plan(%w[migrations feature-slugs lint].map { |name| grader.call(name) })
        )
        allow(RepoPrepPlan).to receive(:for).and_return(RepoPrepPlan::Result.new(commands: [], source: ".syrus.yml", note: nil, error: nil))
        allow(handler).to receive(:workspace_dependency_env).and_return({})
        envs = []
        allow(ProcessRunner).to receive(:new) do |command:, env:, **|
          envs << env
          instance_double(ProcessRunner, run: Struct.new(:timed_out, :exit_status).new(false, command.last == "run-feature-slugs" ? 1 : 0))
        end
        simulate_parent_rebase

        expect { handler.call }.to raise_error(described_class::StackBaseValidationFailed)

        record = workflow.reload.artifact("stack_base_validation_failed")
        expect(record["post_rebase_graders"]).to eq([
          { "name" => "migrations", "outcome" => "passed" },
          { "name" => "feature-slugs", "outcome" => "failed" },
          { "name" => "lint", "outcome" => "not_run" }
        ])
        expect(record["unverified_graders"]).to eq(%w[feature-slugs lint])
        # The same base the grade loop's graders are given, so a focused
        # grader selects the same tests in both places.
        expect(envs).to all(include("SYRUS_BASE_REF" => "origin/#{parent.branch_name}"))
      end

      describe "restoring the head a stack-base repair branch produced" do
        def succeeded_run(kind, position, head_sha, at)
          step = Step.create!(workflow: workflow, kind: kind, position: position, state: "succeeded")
          step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded", head_sha: head_sha,
                            created_at: at, finished_at: at)
        end

        before do
          allow(handler).to receive(:restore_run_checkpoint_if_needed!) { |source, **| @restored = source }
          allow(handler).to receive(:ensure_stack_base_fresh!) { throw :checking_base, @restored }
        end

        # Regression: the trailing pr_open ran on a worker without the
        # replayed head, rebuilt the branch from older work, and replayed that
        # onto the parent again -- which conflicted.
        it "restores the replayed head before the freshness barrier runs" do
          succeeded_run("landing_fix", 10, "1" * 40, 2.hours.ago)
          replay = succeeded_run("stack_base_agent_rebase", 11, "2" * 40, 10.minutes.ago)
          expect { handler.call }.to throw_symbol(:checking_base, replay)
        end

        it "restores landing_fix's repair on top of the replay when the grade loop repaired the tree" do
          succeeded_run("stack_base_agent_rebase", 11, "2" * 40, 10.minutes.ago)
          repair = succeeded_run("landing_fix", 12, "3" * 40, 5.minutes.ago)
          expect { handler.call }.to throw_symbol(:checking_base, repair)
        end

        it "does nothing outside a repair branch" do
          expect { handler.call }.to throw_symbol(:checking_base, nil)
        end
      end

      def publish_stack(remote: nil)
        allow(handler).to receive(:ensure_stack_base_fresh!)
        allow(handler).to receive(:authenticated_git).and_yield("https://x/y")
        allow(handler).to receive(:fetch_remote_branch!).and_return(remote)
        allow(handler).to receive(:close_empty_new_publication_branch!) { throw :confirmed }
        allow(git).to receive(:run).and_return("")
      end

      it "does not release dependents when the published head no longer descends from the live parent" do
        publish_stack
        allow(handler).to receive(:live_stack_parent_sha).and_return("d" * 40)
        allow(handler).to receive(:ancestor?).with(git, "d" * 40, "HEAD").and_return(false)
        allow(handler).to receive(:current_head_sha).and_return("e" * 40)
        allow(handler).to receive(:authenticated_git).and_yield("https://x/y")
        allow(git).to receive(:run)

        expect { handler.call }.to raise_error(described_class::AwaitingStableBase)
      end

      it "rolls a brand-new branch back off the remote when the parent moved between the final check and the push" do
        publish_stack
        allow(handler).to receive(:live_stack_parent_sha).and_return("d" * 40)
        allow(handler).to receive(:ancestor?).and_return(false)
        allow(handler).to receive(:current_head_sha).and_return("e" * 40)
        allow(handler).to receive(:authenticated_git).and_yield("https://x/y")

        expect(git).to receive(:run).with(
          "push", "--force-with-lease=refs/heads/syrus/issue-42:#{"e" * 40}", "https://x/y",
          ":refs/heads/syrus/issue-42", chdir: "/tmp/ws"
        )

        expect { handler.call }.to raise_error(described_class::AwaitingStableBase)
        expect(workflow.reload.artifact("stale_publication_rolled_back")).to include("pushed_sha" => "e" * 40)
        expect(workflow.artifact("awaiting_stable_base")["phase"]).to eq("post_publish")
      end

      it "restores the previous remote tip of an already-published branch" do
        publish_stack(remote: "a" * 40)
        allow(handler).to receive(:live_stack_parent_sha).and_return("d" * 40)
        allow(handler).to receive(:ancestor?).and_return(false)
        allow(handler).to receive(:current_head_sha).and_return("e" * 40)
        allow(handler).to receive(:authenticated_git).and_yield("https://x/y")

        expect(git).to receive(:run).with(
          "push", "--force-with-lease=refs/heads/syrus/issue-42:#{"e" * 40}", "https://x/y",
          "#{"a" * 40}:refs/heads/syrus/issue-42", chdir: "/tmp/ws"
        )

        expect { handler.call }.to raise_error(described_class::AwaitingStableBase)
      end

      describe "leased publication of a non-rebased stacked branch" do
        before do
          allow(handler).to receive(:authenticated_git).and_yield("https://x/y")
          allow(handler).to receive(:ensure_stack_base_fresh!)
          allow(handler).to receive(:confirm_published_stack_base!)
          allow(handler).to receive(:record_accepted_push!)
          allow(handler).to receive(:persist_pushed_all_changes_version!)
          allow(handler).to receive(:close_empty_new_publication_branch!).and_return(true)
        end

        it "pushes conditional on the remote tip observed before publication" do
          allow(handler).to receive(:fetch_remote_branch!).and_return("a" * 40)
          allow(handler).to receive(:ancestor?).with(git, "a" * 40, "HEAD").and_return(true)

          expect(git).to receive(:run).with(
            "push", "--force-with-lease=refs/heads/syrus/issue-42:#{"a" * 40}", "https://x/y",
            "HEAD:refs/heads/syrus/issue-42", chdir: "/tmp/ws"
          )

          handler.call
        end

        it "pushes conditional on the branch still being absent when it did not exist" do
          allow(handler).to receive(:fetch_remote_branch!).and_return(nil)

          expect(git).to receive(:run).with(
            "push", "--force-with-lease=refs/heads/syrus/issue-42:", "https://x/y",
            "HEAD:refs/heads/syrus/issue-42", chdir: "/tmp/ws"
          )

          handler.call
        end

        it "does not roll back a concurrent fast-forward: the leased push is rejected instead of accepted" do
          allow(handler).to receive(:ancestor?).with(git, "a" * 40, "HEAD").and_return(true)
          allow(git).to receive(:run).and_raise(GitRunner::GitError.new([ "push" ], 1, "! [rejected] (stale info)", kind: :push_rejected))
          allow(handler).to receive(:fetch_remote_branch!).and_return("a" * 40, "b" * 40)
          allow(handler).to receive(:record_branch_divergence!)
          allow(handler).to receive(:branch_divergence_message).and_return("diverged")
          expect(handler).not_to receive(:rollback_stale_publication!)

          expect { handler.call }
            .to raise_error(described_class::BranchDiverged)
        end

        it "keeps the ordinary push when the observed tip is not a fast-forward ancestor" do
          allow(handler).to receive(:fetch_remote_branch!).and_return("a" * 40)
          allow(handler).to receive(:ancestor?).with(git, "a" * 40, "HEAD").and_return(false)

          expect(git).to receive(:run).with("push", "https://x/y", "HEAD:refs/heads/syrus/issue-42", chdir: "/tmp/ws")

          handler.call
        end
      end

      it "passes confirmation when the published head descends from the live parent" do
        publish_stack
        allow(handler).to receive(:live_stack_parent_sha).and_return("d" * 40)
        allow(handler).to receive(:ancestor?).with(git, "d" * 40, "HEAD").and_return(true)

        expect { handler.call }.to throw_symbol(:confirmed)
      end

      describe "publishing a branch the stack rebase rewrote" do
        let(:remote_sha) { "f" * 40 }

        before do
          allow(handler).to receive(:fetch_remote_branch!).and_return(remote_sha)
          allow(handler).to receive(:authenticated_git).and_yield("https://x/y")
          allow_any_instance_of(StackBaseFreshness).to receive(:ensure_fresh!).and_return(
            StackBaseFreshness::Result.new(:rebased, parent.branch_name, "a" * 40, "b" * 40, 1)
          )
          allow(handler).to receive(:live_stack_parent_sha).and_return("b" * 40)
          allow(handler).to receive(:ancestor?).and_return(true)
          allow(handler).to receive(:close_empty_new_publication_branch!) { throw :confirmed }
        end

        def classify_as(relation, outcome)
          allow(BranchTruth).to receive(:classify).and_return(branch_truth_result(relation, outcome, remote_sha: remote_sha))
        end

        it "publishes under a lease on the classified remote tip" do
          classify_as(:local_contains_remote, :publish)

          expect(git).to receive(:run).with(
            "push", "--force-with-lease=refs/heads/syrus/issue-42:#{remote_sha}", "https://x/y",
            "HEAD:refs/heads/syrus/issue-42", chdir: "/tmp/ws"
          )

          expect { handler.call }.to throw_symbol(:confirmed)
        end

        # Regression: an Epic-wide stack rebase had already published this
        # Job's work onto the moved parent; pushing the workflow's own copy
        # would only rewrite it back, and reporting it as divergence failed
        # pr_open with "PR branch changed before Syrus could push".
        it "adopts a remote that already holds the same work" do
          classify_as(:equivalent, :adopt_remote)
          expect(git).to receive(:run).with("reset", "--hard", remote_sha, chdir: "/tmp/ws")
          expect(git).not_to receive(:run).with("push", any_args)

          expect { handler.call }.to throw_symbol(:confirmed)
          expect(workflow.reload.artifact(BranchTruth::ADOPTED_ARTIFACT)).to include("remote_sha" => remote_sha)
          expect(workflow.reload.artifact(BranchTruth::ADOPTED_ARTIFACT)).to include(
            "relation" => "equivalent", "remote_sha" => remote_sha, "context" => "stack rebase publication"
          )
        end

        it "adopts the remote when the lease is rejected because a parallel writer published the same work" do
          classify_as(:local_contains_remote, :publish)
          allow(git).to receive(:run).with("push", any_args)
            .and_raise(GitRunner::GitError.new([ "push" ], 1, "! [rejected] (stale info)", kind: :push_rejected))
          allow(git).to receive(:run).with("reset", "--hard", remote_sha, chdir: "/tmp/ws")
          allow(BranchTruth).to receive(:classify).and_return(
            branch_truth_result(:local_contains_remote, :publish, remote_sha: remote_sha),
            branch_truth_result(:remote_ahead, :adopt_remote, remote_sha: remote_sha)
          )

          expect { handler.call }.to throw_symbol(:confirmed)
          expect(workflow.reload.artifact(BranchTruth::ADOPTED_ARTIFACT)).to include("remote_sha" => remote_sha)
          expect(workflow.reload.artifact("branch_divergence")).to be_nil
        end

        # The adopted head is another writer's publication (a parallel stack
        # rebase, plus whatever was pushed on top). This workflow pushed
        # nothing, so when the parent then moves there is nothing of its own
        # to roll back; restoring the tip it saw before its rejected push
        # erased the other writer's work (F151).
        it "does not roll an adopted remote back when the parent then moves" do
          observed_sha = "a" * 40
          allow(handler).to receive(:fetch_remote_branch!).and_return(observed_sha, remote_sha)
          allow(git).to receive(:run).with("push", any_args)
            .and_raise(GitRunner::GitError.new([ "push" ], 1, "! [rejected] (stale info)", kind: :push_rejected))
          allow(git).to receive(:run).with("reset", "--hard", remote_sha, chdir: "/tmp/ws")
          allow(BranchTruth).to receive(:classify).and_return(
            branch_truth_result(:local_contains_remote, :publish, remote_sha: observed_sha),
            branch_truth_result(:remote_ahead, :adopt_remote, remote_sha: remote_sha)
          )
          allow(handler).to receive(:live_stack_parent_sha).and_return("d" * 40)
          allow(handler).to receive(:ancestor?).and_return(false)
          allow(handler).to receive(:current_head_sha).and_return(remote_sha)
          allow(handler).to receive(:authenticated_git).and_yield("https://x/y")

          expect { handler.call }.to raise_error(described_class::AwaitingStableBase)
          expect(workflow.reload.artifact(BranchTruth::ADOPTED_ARTIFACT)).to include("remote_sha" => remote_sha)

          expect(git).not_to have_received(:run).with(
            "push", "--force-with-lease=refs/heads/syrus/issue-42:#{remote_sha}", "https://x/y",
            "#{observed_sha}:refs/heads/syrus/issue-42", chdir: "/tmp/ws"
          )
          expect(workflow.reload.artifact("stale_publication_rolled_back")).to be_nil
        end

        it "reports divergence when the lease is rejected and the new remote holds other work" do
          classify_as(:local_contains_remote, :publish)
          allow(handler).to receive(:record_branch_divergence!)
          allow(handler).to receive(:branch_divergence_message).and_return("diverged")
          allow(git).to receive(:run).and_raise(GitRunner::GitError.new([ "push" ], 1, "! [rejected] (stale info)", kind: :push_rejected))
          allow(BranchTruth).to receive(:classify).and_return(
            branch_truth_result(:local_contains_remote, :publish, remote_sha: remote_sha),
            branch_truth_result(:diverged, :ambiguous, remote_sha: remote_sha)
          )

          expect { handler.call }.to raise_error(described_class::BranchDiverged)
          expect(handler).to have_received(:record_branch_divergence!)
        end

        it "refuses to overwrite remote work the rebase did not preserve" do
          classify_as(:diverged, :ambiguous)
          allow(handler).to receive(:record_branch_divergence!)
          allow(handler).to receive(:branch_divergence_message).and_return("diverged")
          expect(git).not_to receive(:run)

          expect { handler.call }.to raise_error(described_class::BranchDiverged)
        end

        it "refuses to overwrite a remote rebased onto a fresher base than the local copy" do
          classify_as(:local_contains_remote, :rebase_onto_remote)
          allow(handler).to receive(:record_branch_divergence!)
          allow(handler).to receive(:branch_divergence_message).and_return("diverged")
          expect(git).not_to receive(:run)

          expect { handler.call }.to raise_error(described_class::BranchDiverged)
        end
      end
    end
  end

  # Regression: the PR was always authored with the creator's token. A creator
  # who is not a collaborator on the repository -- a Job claimed from them, say
  # -- got a 422 on every attempt, so the Job could never open its PR.
  describe "authoring the pull request" do
    let(:run) do
      pr_open_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running", iteration: pr_open_step.iteration)
    end
    let(:handler) { described_class.new(run) }
    let(:workspace) { prepared_step_workspace(workflow, branch_name: "syrus/direct-#{job.id}") }
    let(:author_client) { GithubClient.new(user: user, access_token: "ghp_test") }
    let(:app_client) { GithubClient.new(user: user, access_token: "ghp_test") }

    before do
      job.update!(state: "running")
      workflow.set_artifact!("pr_title", "T")
      workflow.set_artifact!("pr_body", "B")
      allow(handler).to receive(:push_branch).and_return(:pushed)
      allow(handler).to receive(:close_empty_new_publication_branch!).and_return(false)
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:pr_base_branch).and_return("main")
      allow(GithubClient).to receive(:for_authorship).with(repository: repository, job: job).and_return(author_client)
      allow(GithubClient).to receive(:for).with(repository: repository, user: job.user).and_return(app_client)
      [ author_client, app_client ].each do |client|
        allow(client).to receive(:open_pull_request_for_head).and_return(nil)
        allow(client).to receive(:head_ahead_of_base?).and_return(true)
      end
      allow(author_client).to receive(:create_pull_request).and_return(Struct.new(:number).new(66))
      allow(app_client).to receive(:create_pull_request).and_return(Struct.new(:number).new(77))
      allow(author_client).to receive(:authenticated_login).and_return("octocat")
      allow(author_client).to receive(:collaborator_permission_level).with(repository.slug, "octocat").and_return("read")
      allow(job).to receive(:bot_authored_pull_request?).and_return(false)
      allow(job).to receive(:credential_mode).and_return("pat")
      allow_any_instance_of(Repository).to receive(:app_credential_active?).and_return(true)
    end

    it "opens the PR as the GitHub App when the creator has no push permission" do
      handler.call
      expect(job.reload.pr_number).to eq(77)
      expect(author_client).not_to have_received(:create_pull_request)
    end

    it "opens the PR as the creator when they can push" do
      allow(author_client).to receive(:collaborator_permission_level).and_return("write")

      handler.call
      expect(job.reload.pr_number).to eq(66)
      expect(app_client).not_to have_received(:create_pull_request)
    end

    it "opens as the creator when there is no App credential to fall back to" do
      allow_any_instance_of(Repository).to receive(:app_credential_active?).and_return(false)

      handler.call
      expect(job.reload.pr_number).to eq(66)
      expect(author_client).not_to have_received(:collaborator_permission_level)
    end

    it "opens as the creator when the permission read fails" do
      allow(author_client).to receive(:collaborator_permission_level).and_raise(Octokit::ServerError.new(status: 500))

      handler.call
      expect(job.reload.pr_number).to eq(66)
    end

    it "does not retry as the App because a 422 message says 'must be a collaborator'" do
      allow(author_client).to receive(:collaborator_permission_level).and_return("write")
      allow(author_client).to receive(:create_pull_request).and_raise(Octokit::UnprocessableEntity.new(
        method: :post, url: "https://api.github.com/repos/#{repository.slug}/pulls", status: 422,
        body: { message: "Validation Failed", errors: [ { code: "custom", message: "must be a collaborator" } ] }.to_json,
        response_headers: { "content-type" => "application/json" }
      ))

      expect {
        handler.call
      }.to raise_error(Octokit::UnprocessableEntity)
      expect(app_client).not_to have_received(:create_pull_request)
    end

    it "declares pr_open_no_commits_between from the opener's compare-based signal" do
      allow(app_client).to receive(:head_ahead_of_base?).and_return(false)
      expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |e| expect(e.problem.code).to eq("pr_open_no_commits_between") }
    end
  end
end
