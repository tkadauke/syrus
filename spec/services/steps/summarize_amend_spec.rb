require "rails_helper"
require "tmpdir"
require "open3"

RSpec.describe Steps::SummarizeAmend, :ci_only do
  let(:user)     { Factories.user(name: "Ada Lovelace", email_address: "ada@example.com") }
  let(:repository) { Factories.repository(user: user) }
  let(:job) do
    Factories.job(
      repository: repository,
      issue_title: "Fix failing CI",
      issue_body: "The eager-load grader fails after the prior change."
    )
  end
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "pr_comment") }
  let(:step)     { Step.create!(workflow: workflow, kind: "summarize_amend", position: 0) }
  let(:run)      do
    Run.create!(job: job, step: step, trigger_kind: "pr_comment").tap { |r| r.start!; r.save! }
  end
  let(:handler) { described_class.new(run) }

  around do |ex|
    Dir.mktmpdir("syrus-summarize-amend") do |dir|
      @ws_path = Pathname.new(dir)
      ex.run
    end
  end

  before do
    git_env = {
      "GIT_AUTHOR_NAME"     => "Test",
      "GIT_AUTHOR_EMAIL"    => "test@test.com",
      "GIT_COMMITTER_NAME"  => "Test",
      "GIT_COMMITTER_EMAIL" => "test@test.com"
    }
    sh(git_env, "git -c init.defaultBranch=main init -q #{@ws_path}")
    sh(git_env, "git -C #{@ws_path} config user.name 'Ada Lovelace'")
    sh(git_env, "git -C #{@ws_path} config user.email 'ada@example.com'")
    File.write(@ws_path.join("feature.rb"), "def greet = 'hello'\n")
    sh(git_env, "git -C #{@ws_path} add feature.rb")
    sh(git_env, "git -C #{@ws_path} commit -q -m 'Syrus respond step placeholder'")

    fake_ws = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path,
                              branch_name: "syrus/issue-42-#{job.id}")
    allow(handler).to receive(:workspace).and_return(fake_ws)
  end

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

  describe "skipping agent when upstream step already submitted summary" do
    let(:respond_step) do
      Step.create!(workflow: workflow, kind: "respond", position: 0, next_step_id: step.id)
    end
    let(:respond_run) do
      r = Run.create!(job: job, step: respond_step, trigger_kind: "pr_comment",
                      agent_pr_title: "Address review feedback: extract helper",
                      agent_pr_body:  "Extracted into a helper method.",
                      agent_summary:  "Pulled logic into a shared helper.")
      r.start!; r.succeed!; r.save!
      r
    end

    before { respond_run }

    it "does not invoke the agent" do
      expect(handler).not_to receive(:run_agent)
      handler.call
    end

    it "promotes amend_commit_subject from the upstream run onto workflow artifacts" do
      handler.call
      expect(workflow.reload.artifact("amend_commit_subject")).to eq("Address review feedback: extract helper")
    end

    it "promotes amend_commit_body and summary from the upstream run" do
      handler.call
      workflow.reload
      expect(workflow.artifact("amend_commit_body")).to eq("Extracted into a helper method.")
      expect(workflow.artifact("summary")).to eq("Pulled logic into a shared helper.")
    end

    it "rewrites the commit message using the upstream run's pr_title" do
      handler.call
      expect(commit_message).to start_with("Address review feedback: extract helper")
    end

    context "when an analyze_and_fix run already submitted summary" do
      let(:analyze_step) do
        Step.create!(workflow: workflow, kind: "analyze_and_fix", position: 0, next_step_id: step.id)
      end
      let(:analyze_run) do
        r = Run.create!(job: job, step: analyze_step, trigger_kind: "ci_failure",
                        agent_pr_title: "Fix failing CI: update timeout",
                        agent_pr_body:  "Increased test timeout.")
        r.start!; r.succeed!; r.save!
        r
      end

      before { analyze_run }

      it "does not invoke the agent" do
        expect(handler).not_to receive(:run_agent)
        handler.call
      end

      it "promotes amend_commit_subject from the analyze_and_fix run" do
        handler.call
        expect(workflow.reload.artifact("amend_commit_subject")).to eq("Fix failing CI: update timeout")
      end
    end

    context "when the upstream respond run has no agent_pr_title" do
      let(:blank_respond_run) do
        r = Run.create!(job: job, step: respond_step, trigger_kind: "pr_comment")
        r.start!; r.succeed!; r.save!
        r
      end

      before { blank_respond_run }

      it "invokes the agent normally" do
        stub_agent(title: "Address feedback via agent", body: nil)
        expect(handler).to receive(:run_agent)
        handler.call
      end
    end
  end

  describe "commit message rewrite" do
    it "uses a larger turn budget for the MCP summary handoff" do
      expect(handler).to receive(:run_agent).with(
        prompt: kind_of(String),
        max_turns: described_class::SUMMARIZE_TURN_BUDGET,
        required_mcp_tools: %w[submit_summary],
        disallowed_tools: Steps::Base::METADATA_ONLY_DISALLOWED_TOOLS
      ) do
        run.update!(
          agent_pr_title: "Address review feedback: tighten docstring",
          agent_pr_body: "Tightened the docs.",
          agent_summary: "Addressed review feedback."
        )
      end

      handler.call
    end

    it "amends the placeholder commit subject to the agent-authored title" do
      stub_agent(title: "Address review feedback: tighten docstring", body: "Tightened the docs.")
      handler.call
      expect(commit_message).to start_with("Address review feedback: tighten docstring")
    end

    it "allows deterministic commits on top of the successful upstream run" do
      respond_step = Step.create!(workflow: workflow, kind: "respond", position: 0, next_step_id: step.id)
      upstream_sha = head_sha
      Run.create!(
        job: job,
        step: respond_step,
        trigger_kind: "pr_comment",
        state: "succeeded",
        head_sha: upstream_sha
      )

      File.write(@ws_path.join("formatted.rb"), "class Formatted; end\n")
      sh("git -C #{@ws_path} add formatted.rb")
      sh("git -C #{@ws_path} commit -q -m 'Format: apply deterministic formatting'")
      stub_agent(title: "Address review feedback: tighten docstring", body: "Tightened the docs.")

      handler.call

      expect(workflow.reload.artifact("amend_commit_subject")).to eq("Address review feedback: tighten docstring")
      expect(commit_message).to start_with("Address review feedback: tighten docstring")
    end

    it "refuses to rewrite when the workspace no longer contains the upstream run" do
      respond_step = Step.create!(workflow: workflow, kind: "respond", position: 0, next_step_id: step.id)
      upstream_sha = head_sha
      upstream_run = Run.create!(
        job: job,
        step: respond_step,
        trigger_kind: "pr_comment",
        state: "succeeded",
        head_sha: upstream_sha
      )

      sh("git -C #{@ws_path} checkout --orphan unrelated-head")
      sh("git -C #{@ws_path} rm -rf .")
      File.write(@ws_path.join("wrong_head.rb"), "class WrongHead; end\n")
      sh("git -C #{@ws_path} add wrong_head.rb")
      sh("git -C #{@ws_path} commit -q -m 'Different workspace HEAD'")
      stub_agent(title: "Address review feedback: tighten docstring", body: "Tightened the docs.")

      expect {
        handler.call
      }.to raise_error(
        WorkflowSourceSnapshots::InfrastructureStateError,
        /Run ##{upstream_run.id} head #{upstream_run.head_sha} is absent from the workspace; no trusted workflow source snapshot is available/
      )
      expect(workflow.reload.artifact("amend_commit_subject")).to be_nil
      expect(commit_message).to eq("Different workspace HEAD")
    end

    it "restores a published upstream checkpoint when retrying from a rebuilt workspace" do
      respond_step = Step.create!(workflow: workflow, kind: "respond", position: 0, next_step_id: step.id)
      upstream_sha = head_sha
      upstream_run = Run.create!(
        job: job,
        step: respond_step,
        trigger_kind: "pr_comment",
        state: "succeeded",
        head_sha: upstream_sha
      )
      checkpoint_ref = RunCheckpoint.remote_ref_for(upstream_run)
      checkpoint_remote = @ws_path.dirname.join("checkpoint-#{upstream_run.id}-#{SecureRandom.hex(4)}.git")
      sh("git clone --bare -q #{@ws_path} #{checkpoint_remote}")
      sh("git -C #{@ws_path} push -q file://#{checkpoint_remote} HEAD:#{checkpoint_ref}")
      RunCheckpoint.create!(
        run: upstream_run,
        workflow: workflow,
        step: respond_step,
        job: job,
        repository: repository,
        user: user,
        step_kind: "respond",
        commit_sha: upstream_sha,
        remote_ref: checkpoint_ref,
        status: "published",
        published_at: Time.current
      )

      sh("git -C #{@ws_path} checkout --orphan rebuilt-from-main")
      sh("git -C #{@ws_path} rm -rf .")
      File.write(@ws_path.join("base_only.rb"), "class BaseOnly; end\n")
      sh("git -C #{@ws_path} add base_only.rb")
      sh("git -C #{@ws_path} commit -q -m 'Rebuilt workspace from base'")
      allow(GithubAuthenticatedGit).to receive(:run) do |**_kwargs, &block|
        block.call("file://#{checkpoint_remote}")
      end
      stub_agent(title: "Address review feedback: tighten docstring", body: "Tightened the docs.")

      handler.call

      expect(workflow.reload.artifact("amend_commit_subject")).to eq("Address review feedback: tighten docstring")
      expect(commit_message).to start_with("Address review feedback: tighten docstring")
      expect(@ws_path.join("feature.rb")).to exist
      expect(@ws_path.join("base_only.rb")).not_to exist
    end

    it "fails if the summarize_amend agent changes workspace contents before submitting metadata" do
      allow(handler).to receive(:run_agent) do
        File.write(@ws_path.join("unrelated.rb"), "class Unrelated; end\n")
        sh("git -C #{@ws_path} add unrelated.rb")
        sh("git -C #{@ws_path} commit -q -m 'Unrelated follow-up change'")
        run.update!(
          agent_pr_title: "Address review feedback: tighten docstring",
          agent_pr_body: "Tightened the docs.",
          agent_summary: "Addressed review feedback."
        )
      end

      expect {
        handler.call
      }.to raise_error(Steps::Base::StepFailed, /metadata-only steps must only call MCP tools/)
      expect(commit_message).to eq("Unrelated follow-up change")
      expect(workflow.reload.artifact("amend_commit_subject")).to be_nil
    end

    it "includes amend_commit_body in the message when present" do
      stub_agent(title: "Address review feedback: tighten docstring", body: "Tightened the docs.")
      handler.call
      expect(commit_message).to include("Tightened the docs.")
    end

    it "uses just the subject when body is blank and the owner is the actual commit author" do
      stub_agent(title: "Address review feedback: tighten docstring", body: nil)
      handler.call
      expect(commit_message).to eq("Address review feedback: tighten docstring")
    end

    it "appends the human co-author trailer when the App bot is the actual commit author" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "tkadauke-syrus")
      installation = Factories.installation(user: job.user, account_login: repository.owner)
      job.repository.update!(installation: installation)
      stub_agent(title: "Address review feedback: tighten docstring", body: nil)
      handler.call
      expect(commit_message).to eq("Address review feedback: tighten docstring\n\nCo-Authored-By: Ada Lovelace <ada@example.com>")
    end

    it "does not add 'Closes #N' (follow-up commit, not a PR opener)" do
      stub_agent(title: "Fix lint", body: "Fixed trailing whitespace.")
      handler.call
      expect(commit_message).not_to include("Closes #")
    end

    it "amends cleanly when HEAD is an empty commit (transient CI re-trigger)" do
      # The agentic step left an empty 're-trigger CI' commit at HEAD (a valid
      # response to a transient CI failure with nothing to fix). Relabeling it
      # must not fail with git's "amending would make it empty".
      git_env = {
        "GIT_AUTHOR_NAME" => "Test", "GIT_AUTHOR_EMAIL" => "test@test.com",
        "GIT_COMMITTER_NAME" => "Test", "GIT_COMMITTER_EMAIL" => "test@test.com"
      }
      sh(git_env, "git -C #{@ws_path} commit -q --allow-empty -m 'Trigger CI re-run'")

      stub_agent(title: "Trigger CI re-run after transient rspec failure", body: nil)

      expect { handler.call }.not_to raise_error
      expect(commit_message).to start_with("Trigger CI re-run after transient rspec failure")
      # HEAD is still the (now relabeled) empty commit: no diff against its parent.
      expect(`git -C #{@ws_path} diff --stat HEAD^ HEAD`.strip).to eq("")
    end

    it "raises StepFailed when the agent did not call submit_summary" do
      allow(handler).to receive(:run_agent)
      expect { handler.call }.to raise_error(Steps::Base::StepFailed, /didn't call submit_summary/)
    end

    it "retries ci_failure summarize_amend without provider resume when Codex rejects restored rollout state" do
      workflow.update!(trigger_kind: "ci_failure")
      analyze_step = Step.create!(workflow: workflow, kind: "analyze_and_fix", position: 0, next_step_id: step.id)
      upstream_sha = head_sha
      Run.create!(
        job: job,
        step: analyze_step,
        trigger_kind: "ci_failure",
        state: "succeeded",
        head_sha: upstream_sha,
        step_agent_diff: "diff --git a/app/services/example.rb b/app/services/example.rb\n+class Example; end\n",
        agent_diff: "diff --git a/app/services/example.rb b/app/services/example.rb\n+class Example; end\n"
      )
      workflow.set_artifact!("summary", "Existing PR summary from the initial workflow.")
      calls = []
      allow(handler).to receive(:run_agent) do |**kwargs|
        calls << kwargs
        if calls.one?
          JobLog.append!(
            run: run,
            chunk: "[codex resume] resume for session 019f-missing did not complete successfully: thread/resume failed: rollout-restored-019f-missing.jsonl does not have a canonical rollout filename",
            kind: "system"
          )
          raise Steps::Base::StepFailed, "agent reported error"
        end

        run.update!(
          agent_pr_title: "Fix CI: restore eager-load compatibility",
          agent_pr_body: "Adjusted the service so the eager-load grader passes.",
          agent_summary: "Fixed the eager-load regression."
        )
      end

      expect { handler.call }.not_to raise_error

      expect(calls.size).to eq(2)
      expect(calls.first).not_to include(resume_session_id: nil)
      expect(calls.second).to include(resume_session_id: nil)
      expect(calls.second[:prompt]).to include("original agent session is not available to resume")
      expect(calls.second[:prompt]).to include("Fix failing CI")
      expect(calls.second[:prompt]).to include("The eager-load grader fails after the prior change.")
      expect(calls.second[:prompt]).to include("Existing PR summary from the initial workflow.")
      expect(calls.second[:prompt]).to include("+class Example; end")
      expect(workflow.reload.artifact("amend_commit_subject")).to eq("Fix CI: restore eager-load compatibility")
      expect(commit_message).to start_with("Fix CI: restore eager-load compatibility")
    end
  end

  def sh(*args)
    env, cmd = args.size == 2 ? args : [ {}, args.fetch(0) ]
    out, err, status = Open3.capture3(env, cmd)
    raise "shell failed: #{cmd}\n#{out}\n#{err}" unless status.success?
    out
  end
end
