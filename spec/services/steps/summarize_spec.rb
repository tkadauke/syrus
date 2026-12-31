require "rails_helper"
require "tmpdir"
require "open3"

RSpec.describe Steps::Summarize, :ci_only do
  let(:user)     { Factories.user(name: "Ada Lovelace", email_address: "ada@example.com") }
  let(:repository) { Factories.repository(user: user) }
  let(:job)      { Factories.job(repository: repository) }   # issue_number: 42
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "initial") }
  let(:step)     { Step.create!(workflow: workflow, kind: "summarize", position: 0) }
  let(:run)      do
    Run.create!(job: job, step: step, trigger_kind: "initial").tap { |r| r.start!; r.save! }
  end
  let(:handler) { described_class.new(run) }

  around do |ex|
    Dir.mktmpdir("syrus-summarize") do |dir|
      @ws_path = Pathname.new(dir)
      ex.run
    end
  end

  before do
    # Seed a git repo with a real-file implement commit (not --allow-empty;
    # git refuses to amend an empty commit without --allow-empty, and the
    # production implement step always writes at least one file).
    git_env = {
      "GIT_AUTHOR_NAME"     => "Test",
      "GIT_AUTHOR_EMAIL"    => "test@test.com",
      "GIT_COMMITTER_NAME"  => "Test",
      "GIT_COMMITTER_EMAIL" => "test@test.com"
    }
    sh(git_env, "git -c init.defaultBranch=main init -q #{@ws_path}")
    sh(git_env, "git -C #{@ws_path} config user.name 'Ada Lovelace'")
    sh(git_env, "git -C #{@ws_path} config user.email 'ada@example.com'")
    File.write(@ws_path.join("README.md"), "base\n")
    sh(git_env, "git -C #{@ws_path} add README.md")
    sh(git_env, "git -C #{@ws_path} commit -q -m 'Base commit'")
    sh(git_env, "git -C #{@ws_path} checkout -q -b syrus/issue-42-#{job.id}")
    File.write(@ws_path.join("feature.rb"), "def greet = 'hello'\n")
    sh(git_env, "git -C #{@ws_path} add feature.rb")
    sh(git_env, "git -C #{@ws_path} commit -q -m 'Implement: JOB-42: Add greeting helper'")

    fake_ws = prepared_step_workspace(workflow, path: @ws_path, base_ref: "main",
                              branch_name: "syrus/issue-42-#{job.id}")
    allow(handler).to receive(:workspace).and_return(fake_ws)
  end

  # Stub run_agent to write agent_pr_title/body onto the Run
  # (simulates MCP sidecar writing mid-run), then return success.
  def stub_agent(title:, body: nil, summary: nil)
    allow(handler).to receive(:run_agent) do
      run.update!(agent_pr_title: title, agent_pr_body: body, agent_summary: summary)
    end
  end

  def commit_message
    `git -C #{@ws_path} log -1 --format='%B'`.strip
  end

  def head_sha
    `git -C #{@ws_path} rev-parse HEAD`.strip
  end

  describe "coding handoff workflows" do
    let(:workflow) do
      Workflow.create!(
        job: job,
        trigger_kind: "coding_handoff",
        artifacts: {
          "pr_title" => "Use captured chat title",
          "pr_body" => "Use captured chat body.",
          "summary" => "Captured from chat handoff."
        }
      )
    end

    it "uses captured artifacts instead of invoking a fresh summarizer agent" do
      original_message = commit_message

      expect(handler).not_to receive(:run_agent)
      handler.call

      expect(commit_message).to eq(original_message)
      expect(workflow.reload.artifact("pr_title")).to eq("Use captured chat title")
    end

    it "fails loudly if the coding handoff did not capture summary artifacts" do
      workflow.update!(artifacts: {})

      expect(handler).not_to receive(:run_agent)
      expect {
        handler.call
      }.to raise_error(Steps::Base::StepFailed)
      expect(run.reload.prompt).to be_blank
    end
  end

  describe "when there is no implement run to summarize" do
    # A cancelled implement means the chain was already terminated on purpose.
    # Failing here invents a second failure that then becomes the workflow's
    # reported cause -- a main-branch repair surfaced as "summarize failed"
    # while the real event, a cancelled implement, was buried.
    it "skips rather than failing when the implement step was cancelled" do
      Step.create!(workflow: workflow, kind: "implement", position: 0, state: "cancelled", next_step_id: step.id)

      expect { handler.call }.to raise_error(Steps::Base::StepSkipped) { |error|
        expect(error.reason).to eq("implement_cancelled")
        expect(run.reload.prompt).to be_blank
      }
    end

    # A failed implement is a real failure and must stay one.
    it "still fails when the implement step failed" do
      Step.create!(workflow: workflow, kind: "implement", position: 0, state: "failed", next_step_id: step.id)

      expect { handler.call }.to raise_error(Steps::Base::StepFailed)
      expect(run.reload.prompt).to be_blank
    end
  end

  describe "skipping agent when implement step already submitted summary" do
    let(:implement_step) do
      Step.create!(workflow: workflow, kind: "implement", position: 0, next_step_id: step.id)
    end
    let(:implement_run) do
      r = Run.create!(job: job, step: implement_step, trigger_kind: "initial",
                      agent_pr_title: "Add greeting helper",
                      agent_pr_body:  "Adds a tiny helper.",
                      agent_summary:  "Added a greeting helper method.")
      r.start!; r.succeed!; r.save!
      r
    end

    before { implement_run }

    it "does not invoke the agent" do
      expect(handler).not_to receive(:run_agent)
      handler.call
    end

    it "promotes pr_title from the implement run onto workflow artifacts" do
      handler.call
      expect(workflow.reload.artifact("pr_title")).to eq("Add greeting helper")
    end

    it "promotes pr_body and summary from the implement run" do
      handler.call
      workflow.reload
      expect(workflow.artifact("pr_body")).to eq("Adds a tiny helper.")
      expect(workflow.artifact("summary")).to eq("Added a greeting helper method.")
    end

    it "normalizes binary-tagged UTF-8 summary artifacts" do
      implement_run.assign_attributes(
        agent_pr_title: "Add ● helper".b,
        agent_pr_body: "Adds ● body.".b,
        agent_summary: "Stored ● summary.".b
      )
      allow(handler).to receive(:implement_run_with_summary).and_return(implement_run)

      handler.call

      workflow.reload
      expect(workflow.artifact("pr_title")).to eq("Add ● helper")
      expect(workflow.artifact("pr_body")).to eq("Adds ● body.")
      expect(workflow.artifact("summary")).to eq("Stored ● summary.")
      expect(workflow.artifact("pr_title").encoding).to eq(Encoding::UTF_8)
    end

    it "rewrites the commit message using the implement run's pr_title" do
      handler.call
      expect(commit_message).to start_with("Add greeting helper")
    end
  end

  describe "commit message rewrite" do
    it "uses a larger turn budget for the MCP summary handoff" do
      expect(handler).to receive(:run_agent).with(
        prompt: kind_of(String),
        max_turns: described_class::SUMMARIZE_TURN_BUDGET,
        resume_session_id: nil,
        required_mcp_tools: %w[submit_summary],
        disallowed_tools: Steps::Base::METADATA_ONLY_DISALLOWED_TOOLS
      ) do
        run.update!(
          agent_pr_title: "Add greeting helper",
          agent_pr_body: "Adds a tiny helper.",
          agent_summary: "Added a greeting helper."
        )
      end

      handler.call
    end

    it "uses fresh bounded context instead of resuming the implementation session" do
      implement_step = Step.create!(workflow: workflow, kind: "implement", position: 0, next_step_id: step.id)
      implement_run = Run.create!(
        job: job,
        step: implement_step,
        trigger_kind: "initial",
        state: "succeeded",
        agent_diff: "diff --git a/feature.rb b/feature.rb\n+def greet = 'hi'\n"
      )
      ProviderSession.create!(resumable: implement_run, session_id: "S-implement", transcript_jsonl: "{}\n")

      expect(handler).to receive(:run_agent) do |prompt:, **kwargs|
        expect(kwargs[:resume_session_id]).to be_nil
        expect(prompt).to include("bounded metadata-only context")
        expect(prompt).to include("feature.rb")
        expect(prompt).not_to include("def greet = 'hi'")
        run.update!(
          agent_pr_title: "Add greeting helper",
          agent_pr_body: "Summarized from the bounded implementation diff.",
          agent_summary: "Added a greeting helper."
        )
      end

      handler.call

      expect(workflow.reload.artifact("pr_title")).to eq("Add greeting helper")
    end

    it "amends the placeholder commit subject to the agent-authored pr_title" do
      stub_agent(title: "Add greeting helper", body: "Adds a tiny helper.")
      handler.call
      expect(commit_message).to start_with("Add greeting helper")
    end

    it "reuses a prior summarize run payload when retrying after the commit message was already rewritten" do
      implement_step = Step.create!(workflow: workflow, kind: "implement", position: 0, next_step_id: step.id)
      implement_sha = head_sha
      Run.create!(
        job: job,
        step: implement_step,
        trigger_kind: "initial",
        state: "succeeded",
        head_sha: implement_sha
      )
      prior_summary = Run.create!(
        job: job,
        step: step,
        trigger_kind: "initial",
        state: "failed",
        agent_pr_title: "Add greeting helper",
        agent_pr_body: "Adds a tiny helper.",
        agent_summary: "Added a greeting helper."
      )

      sh("git -C #{@ws_path} commit --amend --allow-empty -q -m 'Add greeting helper' -m 'Closes ##{job.issue_number}' -m 'Adds a tiny helper.'")

      expect(handler).not_to receive(:run_agent)
      handler.call

      expect(workflow.reload.artifact("pr_title")).to eq(prior_summary.agent_pr_title)
      expect(commit_message).to start_with("Add greeting helper")
    end

    it "allows deterministic commits on top of the successful implement run" do
      implement_step = Step.create!(workflow: workflow, kind: "implement", position: 0, next_step_id: step.id)
      implement_sha = head_sha
      Run.create!(
        job: job,
        step: implement_step,
        trigger_kind: "initial",
        state: "succeeded",
        head_sha: implement_sha
      )

      File.write(@ws_path.join("wrong_head.rb"), "class WrongHead; end\n")
      sh("git -C #{@ws_path} add wrong_head.rb")
      sh("git -C #{@ws_path} commit -q -m 'Format: apply deterministic formatting'")
      stub_agent(title: "Add greeting helper", body: "Adds a tiny helper.")

      handler.call

      expect(workflow.reload.artifact("pr_title")).to eq("Add greeting helper")
      expect(commit_message).to start_with("Add greeting helper")
    end

    it "reattaches the workflow branch when workspace HEAD moved to newer main before metadata" do
      implement_step = Step.create!(workflow: workflow, kind: "implement", position: 0, next_step_id: step.id)
      implement_sha = head_sha
      Run.create!(
        job: job,
        step: implement_step,
        trigger_kind: "initial",
        state: "succeeded",
        head_sha: implement_sha
      )

      sh("git -C #{@ws_path} checkout -q main")
      File.write(@ws_path.join("main_only.rb"), "class MainOnly; end\n")
      sh("git -C #{@ws_path} add main_only.rb")
      sh("git -C #{@ws_path} commit -q -m 'Recover stale branches during PR open'")
      main_sha = head_sha
      stub_agent(title: "Add greeting helper", body: "Adds a tiny helper.")

      handler.call

      expect(workflow.reload.artifact("pr_title")).to eq("Add greeting helper")
      expect(commit_message).to start_with("Add greeting helper")
      expect(sh("git -C #{@ws_path} rev-parse --abbrev-ref HEAD").strip).to eq("syrus/issue-42-#{job.id}")
      expect(@ws_path.join("feature.rb")).to exist
      expect(@ws_path.join("main_only.rb")).not_to exist
      expect(head_sha).not_to eq(main_sha)
    end

    it "refuses to rewrite when the workspace no longer contains the successful implement run" do
      implement_step = Step.create!(workflow: workflow, kind: "implement", position: 0, next_step_id: step.id)
      implement_sha = head_sha
      implement_run = Run.create!(
        job: job,
        step: implement_step,
        trigger_kind: "initial",
        state: "succeeded",
        head_sha: implement_sha
      )

      sh("git -C #{@ws_path} checkout --orphan unrelated-head")
      sh("git -C #{@ws_path} rm -rf .")
      File.write(@ws_path.join("wrong_head.rb"), "class WrongHead; end\n")
      sh("git -C #{@ws_path} add wrong_head.rb")
      sh("git -C #{@ws_path} commit -q -m 'Different workspace HEAD'")
      sh("git -C #{@ws_path} branch -f syrus/issue-42-#{job.id} HEAD")
      stub_agent(title: "Add greeting helper", body: "Adds a tiny helper.")

      expect {
        handler.call
      }.to raise_error(WorkflowSourceSnapshots::InfrastructureStateError)
      expect(workflow.reload.artifact("pr_title")).to be_nil
      expect(commit_message).to eq("Different workspace HEAD")
    end

    it "restores a published implement checkpoint when retrying from a rebuilt workspace" do
      implement_step = Step.create!(workflow: workflow, kind: "implement", position: 0, next_step_id: step.id)
      implement_sha = head_sha
      implement_run = Run.create!(
        job: job,
        step: implement_step,
        trigger_kind: "initial",
        state: "succeeded",
        head_sha: implement_sha
      )
      checkpoint_ref = RunCheckpoint.remote_ref_for(implement_run)
      checkpoint_remote = @ws_path.dirname.join("checkpoint-#{implement_run.id}-#{SecureRandom.hex(4)}.git")
      sh("git clone --bare -q #{@ws_path} #{checkpoint_remote}")
      sh("git -C #{@ws_path} push -q file://#{checkpoint_remote} HEAD:#{checkpoint_ref}")
      RunCheckpoint.create!(
        run: implement_run,
        workflow: workflow,
        step: implement_step,
        job: job,
        repository: repository,
        user: user,
        step_kind: "implement",
        commit_sha: implement_sha,
        remote_ref: checkpoint_ref,
        status: "published",
        published_at: Time.current
      )

      sh("git -C #{@ws_path} checkout --orphan rebuilt-from-main")
      sh("git -C #{@ws_path} rm -rf .")
      File.write(@ws_path.join("base_only.rb"), "class BaseOnly; end\n")
      sh("git -C #{@ws_path} add base_only.rb")
      sh("git -C #{@ws_path} commit -q -m 'Rebuilt workspace from base'")
      sh("git -C #{@ws_path} branch -f syrus/issue-42-#{job.id} HEAD")
      allow(GithubAuthenticatedGit).to receive(:run) do |**_kwargs, &block|
        block.call("file://#{checkpoint_remote}")
      end
      stub_agent(title: "Add greeting helper", body: "Adds a tiny helper.")

      handler.call

      expect(workflow.reload.artifact("pr_title")).to eq("Add greeting helper")
      expect(commit_message).to start_with("Add greeting helper")
      expect(@ws_path.join("feature.rb")).to exist
      expect(@ws_path.join("base_only.rb")).not_to exist
    end

    it "restores a verified descendant workflow source snapshot when the implement checkpoint failed" do
      implement_step = Step.create!(workflow: workflow, kind: "implement", position: 0, next_step_id: step.id)
      implement_sha = head_sha
      implement_run = Run.create!(job: job, step: implement_step, trigger_kind: "initial", state: "succeeded", head_sha: implement_sha)
      RunCheckpoint.create!(run: implement_run, workflow: workflow, step: implement_step, job: job,
        repository: repository, user: user, step_kind: "implement", commit_sha: implement_sha,
        remote_ref: RunCheckpoint.remote_ref_for(implement_run), status: "failed", error_message: "GitHub 500")

      File.write(@ws_path.join("formatted.rb"), "class Formatted; end\n")
      sh("git -C #{@ws_path} add formatted.rb")
      sh("git -C #{@ws_path} commit -q -m 'Format validated implementation'")
      snapshot_sha = head_sha
      snapshot_tree = sh("git -C #{@ws_path} rev-parse HEAD^{tree}").strip
      snapshot_ref = "refs/syrus/source-snapshots/runs/#{run.id}"
      snapshot_remote = @ws_path.dirname.join("snapshot-#{run.id}-#{SecureRandom.hex(4)}.git")
      sh("git clone --bare -q #{@ws_path} #{snapshot_remote}")
      sh("git -C #{@ws_path} push -q file://#{snapshot_remote} HEAD:#{snapshot_ref}")
      WorkflowSourceSnapshots.record!(workflow: workflow, creator_step: step, source_sha: snapshot_sha,
        source_ref: snapshot_ref, tree_sha: snapshot_tree)

      sh("git -C #{@ws_path} checkout --orphan rebuilt-from-main")
      sh("git -C #{@ws_path} rm -rf .")
      File.write(@ws_path.join("base_only.rb"), "class BaseOnly; end\n")
      sh("git -C #{@ws_path} add base_only.rb")
      sh("git -C #{@ws_path} commit -q -m 'Rebuilt workspace from base'")
      sh("git -C #{@ws_path} branch -f syrus/issue-42-#{job.id} HEAD")
      allow(GithubAuthenticatedGit).to receive(:run) { |**_kwargs, &block| block.call("file://#{snapshot_remote}") }
      stub_agent(title: "Add greeting helper", body: "Adds a tiny helper.")

      handler.call

      expect(@ws_path.join("feature.rb")).to exist
      expect(@ws_path.join("formatted.rb")).to exist
      expect(head_sha).not_to eq(snapshot_sha) # summarize safely amended the restored commit message
      expect(run.job_logs.pluck(:chunk).join).to include("validated ref, tree, workflow ownership, and ancestry")
    end

    it "falls back to a verified descendant source snapshot when a published checkpoint ref is invalid" do
      implement_step = Step.create!(workflow: workflow, kind: "implement", position: 0, next_step_id: step.id)
      implement_sha = head_sha
      implement_run = Run.create!(job: job, step: implement_step, trigger_kind: "initial", state: "succeeded", head_sha: implement_sha)

      File.write(@ws_path.join("formatted.rb"), "class Formatted; end\n")
      sh("git -C #{@ws_path} add formatted.rb")
      sh("git -C #{@ws_path} commit -q -m 'Format validated implementation'")
      snapshot_sha = head_sha
      snapshot_tree = sh("git -C #{@ws_path} rev-parse HEAD^{tree}").strip
      snapshot_ref = "refs/syrus/source-snapshots/runs/#{run.id}"
      checkpoint_ref = RunCheckpoint.remote_ref_for(implement_run)
      durable_remote = @ws_path.dirname.join("durable-state-#{run.id}-#{SecureRandom.hex(4)}.git")
      sh("git clone --bare -q #{@ws_path} #{durable_remote}")
      sh("git -C #{@ws_path} push -q file://#{durable_remote} HEAD:#{snapshot_ref} HEAD:#{checkpoint_ref}")
      WorkflowSourceSnapshots.record!(workflow: workflow, creator_step: step, source_sha: snapshot_sha,
        source_ref: snapshot_ref, tree_sha: snapshot_tree)
      RunCheckpoint.create!(run: implement_run, workflow: workflow, step: implement_step, job: job,
        repository: repository, user: user, step_kind: "implement", commit_sha: implement_sha,
        remote_ref: checkpoint_ref, status: "published", published_at: Time.current)

      sh("git -C #{@ws_path} checkout --orphan rebuilt-from-main")
      sh("git -C #{@ws_path} rm -rf .")
      File.write(@ws_path.join("base_only.rb"), "class BaseOnly; end\n")
      sh("git -C #{@ws_path} add base_only.rb")
      sh("git -C #{@ws_path} commit -q -m 'Rebuilt workspace from base'")
      sh("git -C #{@ws_path} branch -f syrus/issue-42-#{job.id} HEAD")
      allow(GithubAuthenticatedGit).to receive(:run) { |**_kwargs, &block| block.call("file://#{durable_remote}") }
      stub_agent(title: "Add greeting helper", body: "Adds a tiny helper.")

      handler.call

      expect(@ws_path.join("feature.rb")).to exist
      expect(@ws_path.join("formatted.rb")).to exist
      expect(run.job_logs.pluck(:chunk).join).to include(
        "could not restore #{checkpoint_ref}",
        "evaluating the current workflow source snapshot",
        "validated ref, tree, workflow ownership, and ancestry"
      )
    end

    it "rejects a workflow source snapshot that is not descended from the implementation" do
      implement_step = Step.create!(workflow: workflow, kind: "implement", position: 0, next_step_id: step.id)
      implement_sha = head_sha
      implement_run = Run.create!(job: job, step: implement_step, trigger_kind: "initial", state: "succeeded", head_sha: implement_sha)
      snapshot_ref = "refs/syrus/source-snapshots/runs/#{run.id}"
      snapshot_remote = @ws_path.dirname.join("unrelated-snapshot-#{run.id}-#{SecureRandom.hex(4)}.git")
      sh("git -C #{@ws_path} checkout --orphan unrelated-snapshot")
      sh("git -C #{@ws_path} rm -rf .")
      File.write(@ws_path.join("unrelated.rb"), "class Unrelated; end\n")
      sh("git -C #{@ws_path} add unrelated.rb")
      sh("git -C #{@ws_path} commit -q -m 'Unrelated snapshot'")
      snapshot_sha = head_sha
      snapshot_tree = sh("git -C #{@ws_path} rev-parse HEAD^{tree}").strip
      sh("git clone --bare -q #{@ws_path} #{snapshot_remote}")
      sh("git -C #{@ws_path} push -q file://#{snapshot_remote} HEAD:#{snapshot_ref}")
      WorkflowSourceSnapshots.record!(workflow: workflow, creator_step: step, source_sha: snapshot_sha,
        source_ref: snapshot_ref, tree_sha: snapshot_tree)
      sh("git -C #{@ws_path} branch -f syrus/issue-42-#{job.id} HEAD")
      allow(GithubAuthenticatedGit).to receive(:run) { |**_kwargs, &block| block.call("file://#{snapshot_remote}") }

      expect { handler.call }.to raise_error(WorkflowSourceSnapshots::InfrastructureStateError) do |error|
        cause = error
        cause = cause.cause while cause.cause
        expect(cause).to be_a(GitRunner::GitError)
        expect(cause.exit_status).to eq(1)
        expect(cause.command).to include("--is-ancestor", implement_run.head_sha, snapshot_sha)
      end
      expect(workflow.reload.artifact("pr_title")).to be_nil
    end

    it "fails if the summarize agent changes workspace contents before submitting metadata" do
      allow(handler).to receive(:run_agent) do
        File.write(@ws_path.join("wrong_skill.rb"), "class WrongSkill; end\n")
        sh("git -C #{@ws_path} add wrong_skill.rb")
        sh("git -C #{@ws_path} commit -q -m 'Unrelated content change'")
        run.update!(
          agent_pr_title: "Add greeting helper",
          agent_pr_body: "Adds a tiny helper.",
          agent_summary: "Added a greeting helper."
        )
      end

      expect {
        handler.call
      }.to raise_error(Steps::Base::StepFailed)
      expect(commit_message).to eq("Unrelated content change")
      expect(workflow.reload.artifact("pr_title")).to be_nil
    end

    it "restores the workspace and retries once, warning the agent, when a summarize turn changes it" do
      head_before = head_sha
      prompts = []
      allow(handler).to receive(:run_agent) do |prompt:, disallowed_tools:, **|
        prompts << prompt
        expect(disallowed_tools).to include("Write", "Edit", "Bash")
        if prompts.size == 1
          File.write(@ws_path.join("stray.html"), "<p>stray</p>\n")
        else
          run.update!(agent_pr_title: "Add greeting helper", agent_pr_body: "Adds a tiny helper.", agent_summary: "Added a greeting helper.")
        end
      end

      handler.call

      expect(prompts.size).to eq(2)
      expect(prompts.first).not_to include(Steps::Base::METADATA_ONLY_RETRY_WARNING)
      expect(prompts.last).to include(Steps::Base::METADATA_ONLY_RETRY_WARNING)
      expect(@ws_path.join("stray.html")).not_to exist
      expect(sh("git -C #{@ws_path} rev-parse HEAD~0^{tree}").strip).to eq(sh("git -C #{@ws_path} rev-parse #{head_before}^{tree}").strip)
      expect(workflow.reload.artifact("pr_title")).to eq("Add greeting helper")
    end

    it "includes pr_body in the commit message body when present" do
      stub_agent(title: "Add greeting helper", body: "Adds a tiny helper.")
      handler.call
      expect(commit_message).to include("Adds a tiny helper.")
    end

    it "defensively prepends 'Closes #N' when pr_body does not include it" do
      stub_agent(title: "Add greeting helper", body: "Adds a tiny helper.")
      handler.call
      expect(commit_message).to include("Closes ##{job.issue_number}")
    end

    it "does not double-prepend 'Closes #N' when pr_body already contains it" do
      stub_agent(title: "Add greeting helper",
                 body: "Closes ##{job.issue_number}\n\nAdds a tiny helper.")
      handler.call
      expect(commit_message.scan(/Closes ##{job.issue_number}/).size).to eq(1)
    end

    it "uses just the title when pr_body is blank and the owner is the actual commit author" do
      stub_agent(title: "Add greeting helper", body: nil)
      handler.call
      expect(commit_message).to eq("Add greeting helper")
    end

    it "appends the human co-author trailer when the App bot is the actual commit author" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "tkadauke-syrus")
      installation = Factories.installation(user: job.user, account_login: repository.owner)
      job.repository.update!(installation: installation)
      stub_agent(title: "Add greeting helper", body: nil)
      handler.call
      expect(commit_message).to eq("Add greeting helper\n\nCo-Authored-By: Ada Lovelace <ada@example.com>")
    end

    it "amends cleanly when the implement HEAD is an empty commit" do
      # Parity with SummarizeAmend: relabeling an empty commit must not fail
      # with git's "amending would make it empty".
      git_env = {
        "GIT_AUTHOR_NAME" => "Test", "GIT_AUTHOR_EMAIL" => "test@test.com",
        "GIT_COMMITTER_NAME" => "Test", "GIT_COMMITTER_EMAIL" => "test@test.com"
      }
      sh(git_env, "git -C #{@ws_path} commit -q --allow-empty -m 'placeholder empty'")

      stub_agent(title: "Add greeting helper", body: nil)

      expect { handler.call }.not_to raise_error
      expect(commit_message).to start_with("Add greeting helper")
      expect(`git -C #{@ws_path} diff --stat HEAD^ HEAD`.strip).to eq("")
    end

    it "does not add 'Closes #N' for cron jobs (no issue_number)" do
      cron_task = ScheduledTasks::Task.create!(
        user: job.user, repository: job.repository,
        name: "Sweep dead code", prompt: "Look for dead code.",
        kind: "cron", cron_expression: "0 9 * * 1", pr_pileup_policy: "skip"
      )
      cron_job = Job.create!(
        user: job.user, repository: job.repository,
        kind: "cron", scheduled_task_id: cron_task.id
      )
      cron_workflow = Workflow.create!(job: cron_job, trigger_kind: "initial")
      cron_step     = Step.create!(workflow: cron_workflow, kind: "summarize", position: 0)
      cron_run      = Run.create!(job: cron_job, step: cron_step, trigger_kind: "initial")
                         .tap { |r| r.start!; r.save! }

      cron_handler = described_class.new(cron_run)
      allow(cron_handler).to receive(:workspace).and_return(
        prepared_step_workspace(workflow, path: @ws_path, base_ref: "main", branch_name: "syrus/scheduled-1-2")
      )
      allow(cron_handler).to receive(:run_agent) do
        cron_run.update!(agent_pr_title: "Sweep dead code", agent_pr_body: "Removed unused methods.")
      end

      cron_handler.call
      expect(commit_message).not_to include("Closes #")
      expect(commit_message).not_to include("Co-Authored-By:")
    end

    it "raises StepFailed when the agent did not call submit_summary (title blank)" do
      allow(handler).to receive(:run_agent)  # agent bails without calling submit_summary
      expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
        expect(error.problem.code).to eq("missing_required_tool_call")
        expect(error.evidence).to include(tool: "submit_summary")
      end
    end
  end

  def sh(*args)
    env, cmd = args.size == 2 ? args : [ {}, args.fetch(0) ]
    out, err, status = Open3.capture3(env, cmd)
    raise "shell failed: #{cmd}\n#{out}\n#{err}" unless status.success?
    out
  end
end
