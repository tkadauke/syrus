require "rails_helper"
require "tmpdir"

RSpec.describe Steps::Implement do
  let_it_be(:job)      { Factories.job }
  let(:workflow) { job.workflows.last }
  let(:step)     { workflow.steps.find_by(kind: "implement") }
  let(:run)      do
    step.runs.first || step.runs.create!(job: job, trigger_kind: workflow.trigger_kind)
  end
  let(:handler)  { described_class.new(run) }

  around do |ex|
    Dir.mktmpdir("syrus-implement") do |dir|
      @ws_path = Pathname.new(dir)
      ex.run
    end
  end

  before do
    fake_ws = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path)
    allow(handler).to receive(:workspace).and_return(fake_ws)
    allow(handler).to receive(:run_agent)
    allow(handler).to receive(:commit_agent_changes)
    allow(handler).to receive(:assert_branch_history_intact!)
    allow(handler).to receive(:diff_against_default).and_return("diff --git a/foo.rb b/foo.rb\n+bar")
    allow(handler).to receive(:diff_against_sha).and_return("diff --git a/foo.rb b/foo.rb\n+bar")
    allow(handler).to receive(:head_sha).and_return("abc123")
    allow(handler).to receive(:main_branch_context).and_return(nil)
    allow(RunCheckpointPublisher).to receive(:publish!)

    issue = Struct.new(:title, :body).new("Add greeting helper", "We need a greeting helper.")
    allow(handler).to receive(:fetch_issue).and_return(issue)
    allow(handler).to receive(:fetch_initial_issue_comments).and_return([])
  end

  describe "prompt building" do
    it "uses the shared agentic change path to commit and capture the diff" do
      expect(handler).to receive(:commit_agent_changes)
        .with(a_string_starting_with("Implement: #{job.slug}:"))
      expect(handler).to receive(:assert_branch_history_intact!)

      handler.call

      expect(run.reload.agent_diff).to eq("diff --git a/foo.rb b/foo.rb\n+bar")
      expect(run.head_sha).to eq("abc123")
    end

    it "persists an immutable diff review version before any source diff read" do
      allow(handler).to receive(:head_sha).and_return("base123", "head456")
      allow(handler).to receive(:diff_against_default).and_return(<<~DIFF)
        diff --git a/foo.rb b/foo.rb
        index 1111111..2222222 100644
        --- a/foo.rb
        +++ b/foo.rb
        @@ -1 +1,2 @@
         old
        +bar
      DIFF
      allow(handler).to receive(:diff_against_sha).with("base123").and_return(<<~DIFF)
        diff --git a/foo.rb b/foo.rb
        index 1111111..2222222 100644
        --- a/foo.rb
        +++ b/foo.rb
        @@ -1 +1,2 @@
         old
        +bar
      DIFF

      expect(GithubClient).not_to receive(:for)

      handler.call

      version = job.diff_review_versions.sole
      expect(version).to have_attributes(
        workflow_id: workflow.id,
        run_id: run.id,
        base_sha: "base123",
        head_sha: "head456",
        trigger_kind: "initial",
        label: "Initial implementation",
        reason: "initial"
      )
      expect(version.files_snapshot).to contain_exactly(
        "path" => "foo.rb",
        "status" => "modified",
        "additions" => 1,
        "deletions" => 0,
        "patch" => "@@ -1 +1,2 @@\n old\n+bar\n"
      )
    end

    it "uses the fetched issue title in the commit subject, not a job.slug fallback" do
      original_definition = job.slice(:issue_title, :issue_body)
      expect(handler).to receive(:commit_agent_changes)
        .with("Implement: #{job.slug}: Add greeting helper")

      handler.call

      expect(job.reload.slice(:issue_title, :issue_body)).to eq(original_definition)
    end

    it "builds and persists the prompt from Prompts::Implement" do
      handler.call
      expect(run.reload.prompt).to include("Add greeting helper")
      expect(run.reload.prompt).to include("Original issue body")
      expect(run.reload.prompt).to include("Phased execution note: you're running the **implement** step")
      expect(run.reload.prompt).not_to include("quality graders flagged issues")
    end

    it "raises a distinct retryable failure when a no-diff agent waited on background work" do
      allow(handler).to receive(:diff_against_default).and_return("")
      allow(handler).to receive(:run_agent) do
        run.create_provider_session!(
          provider: run.agent_provider,
          session_id: "background-wait",
          transcript_jsonl: [
            {
              "type" => "assistant",
              "message" => {
                "content" => [
                  { "type" => "tool_use", "name" => "Bash", "id" => "u1", "input" => { "command" => "bin/rspec-fast &" } }
                ]
              }
            }.to_json,
            {
              "type" => "assistant",
              "message" => {
                "content" => [
                  { "type" => "text", "text" => "I'll wait for the completion notification." }
                ]
              }
            }.to_json
          ].join("\n")
        )
      end

      expect { handler.call }.to raise_error(
        Steps::Base::AgentGaveUpWaiting,
        /background command or ScheduleWakeup/
      )
    end

    it "raises no_changes when a Codex-style no-op run validates the existing fix" do
      allow(handler).to receive(:diff_against_default).and_return("")
      allow(handler).to receive(:run_agent) do
        run.create_provider_session!(
          provider: run.agent_provider,
          session_id: "clean-noop",
          transcript_jsonl: [
            {
              "type" => "assistant",
              "message" => {
                "content" => [
                  {
                    "type" => "tool_use",
                    "name" => "Bash",
                    "id" => "u1",
                    "input" => { "command" => "git fetch origin main && git status --short" }
                  }
                ]
              }
            }.to_json,
            {
              "type" => "assistant",
              "message" => {
                "content" => [
                  {
                    "type" => "tool_use",
                    "name" => "Bash",
                    "id" => "u2",
                    "input" => { "command" => "bundle exec rspec spec/services/chat_epic_proposal_materializer_spec.rb" }
                  }
                ]
              }
            }.to_json,
            {
              "type" => "assistant",
              "message" => {
                "content" => [
                  {
                    "type" => "text",
                    "text" => "The requested fix and regression spec are already present. " \
                      "The focused spec passes, ScheduleWakeup is not relevant for this workflow run, " \
                      "and the repository tree is clean, so I made no changes."
                  }
                ]
              }
            }.to_json
          ].join("\n")
        )
      end

      expect { handler.call }.to raise_error(Steps::Base::NoChangesProduced)
      expect(run.reload.agent_outcome).to eq("no_changes_produced")
    end

    it "records an empty initial issue comment artifact when the issue has no comments" do
      handler.call

      expect(workflow.reload.artifact("initial_issue_comments")).to eq([])
      expect(run.reload.prompt).not_to include("Subsequent issue comments")
    end

    it "includes Epic context without expanding the current Job scope" do
      epic = Factories.epic(
        user: job.user,
        repository: job.repository,
        title: "Syrus CLI and test planning",
        description: "Track one builds the Rails planning step. Track two builds the Go CLI."
      )
      job.update!(epic: epic)

      handler.call

      prompt = run.reload.prompt
      expect(prompt).to include("#{epic.slug}: Syrus CLI and test planning")
      expect(prompt).to include("Track one builds the Rails planning step")
      expect(prompt).to include("Do not implement the entire Epic")
      expect(prompt).to include("Implement only the Job described above")
    end

    it "records initial issue comments and includes them in the implement prompt" do
      comments = [
        { "author" => "octavia", "body" => "The original scope is too broad; only update the API.", "created_at" => "2026-05-01T10:00:00Z" },
        { "author" => "lucius", "body" => "Also keep the existing endpoint name.", "created_at" => "2026-05-01T11:00:00Z" }
      ]
      allow(handler).to receive(:fetch_initial_issue_comments).and_return(comments)

      handler.call

      expect(workflow.reload.artifact("initial_issue_comments")).to eq(comments)
      prompt = run.reload.prompt
      expect(prompt).to include("Subsequent issue comments")
      expect(prompt.index("The original scope is too broad")).to be < prompt.index("Also keep the existing endpoint name")
    end

    it "fetches issue comments chronologically and filters Syrus-authored bot noise" do
      AppSetting.current.update!(github_app_slug: "tkadauke-syrus")
      job.user.update!(github_token: "ghp_test")
      comments = [
        { user: { login: "tkadauke-syrus[bot]" }, body: "Syrus internal bookkeeping", created_at: "2026-05-01T11:00:00Z" },
        { user: { login: "tkadauke-syrus[bot]" }, body: "<!-- syrus-relayed-comment -->\nSyrus on behalf of @lucius\n\nSecond clarification",
          created_at: "2026-05-01T11:00:00Z" },
        { user: { login: "octavia" }, body: "First clarification", created_at: "2026-05-01T10:00:00Z" }
      ]
      url = "https://api.github.com/repos/#{job.repository.slug}/issues/#{job.issue_number}/comments"
      stub_request(:get, %r{\A#{Regexp.escape(url)}(?:\?.*)?\z})
        .to_return(body: comments.to_json, headers: { "Content-Type" => "application/json" })
      allow(handler).to receive(:fetch_initial_issue_comments).and_call_original

      handler.call

      comments = workflow.reload.artifact("initial_issue_comments")
      expect(comments.map { |comment| comment["body"] }).to eq([
        "First clarification",
        "<!-- syrus-relayed-comment -->\nSyrus on behalf of @lucius\n\nSecond clarification"
      ])
      expect(run.reload.prompt).not_to include("Syrus internal bookkeeping")
    end

    it "appends recorded grade failure feedback to the prompt" do
      workflow.set_artifact!("iterations", [
        [
          {
            "name" => "tests",
            "status" => "failed",
            "required" => true,
            "exit_code" => 1,
            "log_path" => ".syrus/grade-output/iteration-1/tests.log",
            "output" => "expected greeting helper to exist"
          }
        ]
      ])

      handler.call

      expect(run.reload.prompt).to include("Add greeting helper")
      expect(run.reload.prompt).to include("The previous iteration's quality graders flagged issues")
      expect(run.reload.prompt).to include("Iteration 1")
      expect(run.reload.prompt).to include("tests (exit 1)")
      expect(run.reload.prompt).to include("expected greeting helper to exist")
    end

    it "appends main_branch_repair preflight failure commands and output to the prompt" do
      workflow.update!(trigger_kind: "main_branch_repair")
      workflow.set_artifact!("preflight_failures", [
        {
          "name" => "rspec-ci",
          "command" => "bin/rspec-ci",
          "status" => "failed",
          "required" => true,
          "exit_code" => 1,
          "log_path" => ".syrus/grade-output/preflight/rspec-ci.log",
          "output" => "Failures:\n  expected true, got false\n"
        }
      ])

      handler.call

      prompt = run.reload.prompt
      expect(prompt).to include("The main-branch repair preflight failed")
      expect(prompt).to include("Reproduce with: bin/rspec-ci")
      expect(prompt).to include("expected true, got false")
      expect(prompt).to include("commit the repair before optional full-suite")
    end

    it "tells the repair agent which preflight graders had no conclusive result, so it does not chase them" do
      workflow.update!(trigger_kind: "main_branch_repair")
      workflow.set_artifact!("preflight_failures", [
        { "name" => "react-tests-ci", "command" => "npm run test:ci", "status" => "failed", "required" => true,
          "outcome" => "test_failed", "exit_code" => 1, "output" => "1 failed\n" }
      ])
      workflow.set_artifact!("preflight_unproven", [
        { "name" => "e2e", "command" => "bin/test-e2e", "status" => "failed", "required" => true, "outcome" => "inconclusive" }
      ])

      handler.call

      prompt = run.reload.prompt
      expect(prompt).to include("Reproduce with: npm run test:ci")
      expect(prompt).to include("produced no conclusive result (for example a timeout), so they are not known to be broken: e2e.")
    end

    it "includes exact commands, named failing examples, exit metadata and durable references for preflight failures" do
      workflow.update!(trigger_kind: "main_branch_repair")
      workflow.set_artifact!("preflight_failures", [
        {
          "name" => "rspec-ci", "command" => "bin/rspec-ci", "status" => "failed", "required" => true,
          "outcome" => "test_failed", "outcome_reason" => "nonzero_exit_with_evidence", "exit_code" => 1,
          "log_path" => ".syrus/grade-output/preflight/rspec-ci.log", "junit_output" => "tmp/junit.xml",
          "failed_tests" => [ "spec/models/foo_spec.rb[1:1]" ], "source_sha" => "abc123", "run_id" => 42,
          "output" => "Failures:\n  boom\n"
        }
      ])

      handler.call

      prompt = run.reload.prompt
      expect(prompt).to include("Reproducible preflight failure evidence:")
      expect(prompt).to include("command: bin/rspec-ci", "outcome: test_failed (nonzero_exit_with_evidence)", "exit code: 1")
      expect(prompt).to include("failing examples: spec/models/foo_spec.rb[1:1]", "junit: tmp/junit.xml", "run: RUN-42", "source sha: abc123")
    end

    it "captures a clean committed diff when the agent times out after committing" do
      initialize_git_workspace
      fake_ws = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path, base_ref: "origin/main")
      allow(handler).to receive(:workspace).and_return(fake_ws)
      allow(handler).to receive(:run_agent) do
        File.write(@ws_path.join("feature.rb"), "def greet = 'hello'\n")
        sh("git -C #{@ws_path} add feature.rb")
        sh("git -C #{@ws_path} commit -q -m 'repair main'")
        raise Steps::Base::AgentTimedOut, "agent timed out"
      end
      allow(handler).to receive(:commit_agent_changes).and_call_original
      allow(handler).to receive(:assert_branch_history_intact!).and_call_original
      allow(handler).to receive(:diff_against_default).and_call_original
      allow(handler).to receive(:diff_against_sha).and_call_original
      allow(handler).to receive(:head_sha).and_call_original
      run.update!(prompt: "repair prompt")

      expect { handler.call }.not_to raise_error

      run.reload
      expect(run.agent_diff).to include("def greet = 'hello'")
      expect(run.step_agent_diff).to include("def greet = 'hello'")
      expect(step.reload.details).to include("captured_after_agent_timeout" => true)
      expect(RunCheckpointPublisher).to have_received(:publish!).with(run: run, workspace: fake_ws, log: anything)
    end

    it "does not capture a timeout result when the agent leaves uncommitted changes" do
      initialize_git_workspace
      fake_ws = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path, base_ref: "origin/main")
      allow(handler).to receive(:workspace).and_return(fake_ws)
      allow(handler).to receive(:run_agent) do
        File.write(@ws_path.join("feature.rb"), "def greet = 'hello'\n")
        raise Steps::Base::AgentTimedOut, "agent timed out"
      end
      allow(handler).to receive(:assert_branch_history_intact!).and_call_original
      allow(handler).to receive(:diff_against_sha).and_call_original
      allow(handler).to receive(:head_sha).and_call_original
      run.update!(prompt: "repair prompt")

      expect { handler.call }.to raise_error(Steps::Base::AgentTimedOut)
      expect(run.reload.agent_diff).to be_nil
      expect(step.reload.details).not_to include("captured_after_agent_timeout" => true)
    end

    it "appends needs_work adversarial_review findings to the prompt" do
      workflow.set_artifact!("adversarial_review_iterations", [
        { "iteration" => 1, "verdict" => "needs_work", "critique" => "The rescue clause swallows a real error." },
        { "iteration" => 2, "verdict" => "approved", "critique" => "Looks fine now." }
      ])

      handler.call

      prompt = run.reload.prompt
      expect(prompt).to include("Add greeting helper")
      expect(prompt).to include("An independent adversarial-review agent examined the previous iteration")
      expect(prompt).to include("Iteration 1:\nThe rescue clause swallows a real error.")
      expect(prompt).not_to include("Looks fine now.")
    end

    it "appends needs_work visual_review findings to the prompt" do
      workflow.set_artifact!("visual_review_iterations", [
        { "iteration" => 1, "verdict" => "needs_work", "critique" => "The button overlaps the header on mobile." }
      ])

      handler.call

      prompt = run.reload.prompt
      expect(prompt).to include("An independent visual-QA agent drove a browser")
      expect(prompt).to include("The button overlaps the header on mobile.")
    end

    it "does not mention review feedback when no needs_work iterations are recorded" do
      handler.call

      prompt = run.reload.prompt
      expect(prompt).not_to include("adversarial-review agent")
      expect(prompt).not_to include("visual-QA agent")
    end

    it "skips prompt rebuild when run.prompt is already set" do
      run.update!(prompt: "pre-set prompt content")
      expect(Prompts::Implement).not_to receive(:new)
      handler.call
      expect(run.reload.prompt).to eq("pre-set prompt content")
    end

    context "prompt injectors" do
      after { Syrus::PluginRegistry.reset! }

      it "includes output from a registered prompt injector in the assembled prompt" do
        injector = Class.new do
          def call(repository:, job:) = "Plugin-injected context: review the schema changes."
        end.new
        register_prompt_context_provider(injector)

        handler.call

        expect(run.reload.prompt).to include("Plugin-injected context: review the schema changes.")
      end

      it "passes the step's repository and job to the injector" do
        received = {}
        injector = Class.new do
          attr_accessor :received
          def call(repository:, job:)
            self.received = { repository: repository, job: job }
            nil
          end
        end.new
        register_prompt_context_provider(injector)

        handler.call

        expect(injector.received[:repository]).to eq(job.repository)
        expect(injector.received[:job]).to eq(job)
      end

      it "skips injectors that return nil without raising" do
        register_prompt_context_provider(Class.new do
          def call(repository:, job:) = nil
        end.new)

        expect { handler.call }.not_to raise_error
        expect(run.reload.prompt).to include("Add greeting helper")
      end

      it "appends output from multiple injectors in registration order" do
        %w[Alpha Beta].each do |label|
          register_prompt_context_provider(Class.new do
            define_method(:call) { |repository:, job:| "Injected by #{label}" }
          end.new)
        end

        handler.call

        prompt = run.reload.prompt
        expect(prompt.index("Injected by Alpha")).to be < prompt.index("Injected by Beta")
      end
    end

    context "when workflow has replay_context in artifacts" do
      before { workflow.update!(artifacts: { "replay_context" => "Please fix the failing tests." }) }

      it "includes the operator context in the prompt" do
        handler.call
        expect(run.reload.prompt).to include("Please fix the failing tests.")
        expect(run.reload.prompt).to include("Additional context from the operator")
      end

      it "positions the context between the issue content and the git safety block" do
        handler.call
        prompt = run.reload.prompt
        issue_pos   = prompt.index("Add greeting helper")
        context_pos = prompt.index("Additional context from the operator")
        safety_pos  = prompt.index("Git pipeline contract")
        expect(context_pos).to be > issue_pos
        expect(safety_pos).to be > context_pos
      end
    end

    context "when workflow has no replay_context" do
      it "does not inject an operator context section" do
        handler.call
        expect(run.reload.prompt).not_to include("Additional context from the operator")
      end
    end

    describe "main branch context" do
      context "when main has new commits since the job was filed" do
        before do
          allow(handler).to receive(:main_branch_context).and_return(
            "## Recent changes to main since this Job was filed\n\n" \
            "The following commits landed on the default branch after this Job was created.\n\n" \
            "abc1234 Fix authentication bug\ndef5678 Update dependencies"
          )
        end

        it "includes the recent-changes section in the prompt" do
          handler.call
          expect(run.reload.prompt).to include("Recent changes to main since this Job was filed")
          expect(run.reload.prompt).to include("Fix authentication bug")
        end

        it "positions the section after the issue body" do
          handler.call
          prompt = run.reload.prompt
          issue_pos   = prompt.index("Add greeting helper")
          changes_pos = prompt.index("Recent changes to main since this Job was filed")
          expect(changes_pos).to be > issue_pos
        end
      end

      context "when main has not moved since filing" do
        before do
          allow(handler).to receive(:main_branch_context).and_return(nil)
        end

        it "does not include the recent-changes section" do
          handler.call
          expect(run.reload.prompt).not_to include("Recent changes to main since this Job was filed")
        end
      end

      def recent_changes_section
        # Stop at the agent boundary so later diff capture cannot affect the git checks.
        allow(handler).to receive(:run_agent) { throw :prompt_ready }
        expect { handler.call }.to throw_symbol(:prompt_ready)
        run.reload.prompt[/^## Recent changes to main.*?(?=^## |\z)/m]&.strip
      end

      context "when computing the context from git" do
        let(:git) { instance_double(GitRunner) }
        let(:range) { "base000..origin/#{job.repository.default_branch}" }
        let(:capture_ok) do
          result = ProcessRunner::Result.new(
            exit_status: 0, timed_out: false, stopped: false, silent_timed_out: false,
            operator_killed: false, aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
          )
          ->(stdout, truncated: false) do
            ProcessRunner::CaptureResult.new(result: result, stdout: stdout, stderr: "",
                                             stdout_truncated: truncated, stderr_truncated: false)
          end
        end

        before do
          allow(handler).to receive(:main_branch_context).and_call_original
          allow(GitRunner).to receive(:new).and_return(git)
          allow(git).to receive(:run).with("log", "--oneline", any_args).and_return(commit_log)
          allow(git).to receive(:run).with("rev-list", "-1", any_args).and_return("base000\n")
          allow(git).to receive(:run).with("diff", "--name-only", "--no-renames", range, any_args).and_return(names)
        end

        context "when the base is far behind main" do
          let(:commit_log) { (1..961).map { |i| format("%07x Change number %d", i, i) }.join("\n") + "\n" }
          let(:names) do
            (1..2_944).map { |i| i.even? ? "app/models/m#{i}.rb" : "spec/models/s#{i}_spec.rb" }
              .push("README.md").join("\n") + "\n"
          end

          it "summarizes without ever asking git for the full patch" do
            expect(git).not_to receive(:capture)
            expect(git).not_to receive(:run).with("diff", range, any_args)
            expect(git).not_to receive(:run).with("diff", "--shortstat", any_args)

            context = recent_changes_section

            expect(context).to start_with("## Recent changes to main since this Job was filed")
            expect(context).to include("Main moved substantially: 961 commits, 2945 files changed.")
            expect(context).to include("- app/models/ (1472 files)")
            expect(context).to include("- spec/models/ (1472 files)")
            expect(context).to include("- (repository root) (1 file)")
            expect(context).to include("0000001 Change number 1")
            expect(context).to include("0000032 Change number 50")
            expect(context).not_to include("Change number 51\n")
            expect(context).to include("… and 911 older commits")
            expect(context.bytesize).to be < Steps::Implement::MAX_MAIN_DIFF_BYTES
            run.update!(prompt: nil)
            expect(recent_changes_section).to eq(context)
          end
        end

        context "when few files changed but by many lines" do
          let(:commit_log) { "abc1234 Regenerate fixtures\n" }
          let(:names) { "spec/fixtures/huge.json\n" }

          it "summarizes from --shortstat without capturing the patch" do
            allow(git).to receive(:run).with("diff", "--shortstat", "--no-renames", range, any_args)
              .and_return(" 1 file changed, 90000 insertions(+), 12 deletions(-)\n")
            expect(git).not_to receive(:capture)

            context = recent_changes_section

            expect(context).to include("1 commits, 1 files changed (1 file changed, 90000 insertions(+), 12 deletions(-))")
            expect(context).to include("- spec/fixtures/ (1 file)")
            expect(context).to include("abc1234 Regenerate fixtures")
          end
        end

        context "when the drift is small" do
          let(:commit_log) { "abc1234 Fix authentication bug\n" }
          let(:names) { "app/auth.rb\n" }

          before do
            allow(git).to receive(:run).with("diff", "--shortstat", "--no-renames", range, any_args)
              .and_return(" 1 file changed, 1 insertion(+)\n")
          end

          it "includes the patch from a size-limited capture" do
            expect(git).to receive(:capture)
              .with("diff", range, chdir: @ws_path.to_s, limit: Steps::Implement::MAX_MAIN_DIFF_BYTES + 1)
              .and_return(capture_ok.call("diff --git a/app/auth.rb b/app/auth.rb\n+fixed\n"))

            context = recent_changes_section

            expect(context).to start_with("## Recent changes to main since this Job was filed")
            expect(context).to include("+fixed")
          end

          it "falls back to the summary when the capture hit its limit" do
            allow(git).to receive(:capture)
              .and_return(capture_ok.call("x" * (Steps::Implement::MAX_MAIN_DIFF_BYTES + 1), truncated: true))

            context = recent_changes_section

            expect(context).to include("Main moved substantially: 1 commits, 1 files changed")
            expect(context).not_to include("xxxx")
          end
        end
      end

      context "when trigger_kind is not initial or retry" do
        before do
          allow(handler).to receive(:main_branch_context).and_call_original
          workflow.update!(trigger_kind: "pr_comment")
        end

        it "returns nil without attempting any git commands" do
          git = GitRunner.new
          allow(GitRunner).to receive(:new).and_return(git)
          expect(git).not_to receive(:run)
          expect(git).not_to receive(:capture)
          result = recent_changes_section
          expect(result).to be_nil
        end
      end
    end

    context "prompt injector plugins" do
      after { Syrus::PluginRegistry.reset! }

      it "appends injected context text from a registered prompt_injector" do
        injector = Class.new do
          def call(repository:, job:) = "Plugin-injected context: review the schema changes."
        end.new
        register_prompt_context_provider(injector)

        handler.call

        expect(run.reload.prompt).to include("Plugin-injected context: review the schema changes.")
      end

      it "passes the step's repository and job to the injector" do
        received = {}
        injector = Class.new do
          attr_accessor :received
          def call(repository:, job:)
            self.received = { repository: repository, job: job }
            nil
          end
        end.new
        register_prompt_context_provider(injector)

        handler.call

        expect(injector.received[:repository]).to eq(job.repository)
        expect(injector.received[:job]).to eq(job)
      end

      it "skips injectors that return nil without raising" do
        register_prompt_context_provider(Class.new do
          def call(repository:, job:) = nil
        end.new)

        expect { handler.call }.not_to raise_error
        expect(run.reload.prompt).to include("Add greeting helper")
      end

      it "appends output from multiple injectors in registration order" do
        %w[Alpha Beta].each do |label|
          register_prompt_context_provider(Class.new do
            define_method(:call) { |repository:, job:| "Injected by #{label}" }
          end.new)
        end

        handler.call

        prompt = run.reload.prompt
        expect(prompt.index("Injected by Alpha")).to be < prompt.index("Injected by Beta")
      end
    end
  end

  def initialize_git_workspace
    sh("git init -q -b main #{@ws_path}")
    sh("git -C #{@ws_path} config user.name Test")
    sh("git -C #{@ws_path} config user.email test@example.com")
    File.write(@ws_path.join("README.md"), "hello\n")
    sh("git -C #{@ws_path} add README.md")
    sh("git -C #{@ws_path} commit -q -m initial")
    sh("git -C #{@ws_path} update-ref refs/remotes/origin/main HEAD")
    sh("git -C #{@ws_path} checkout -q -b syrus/direct-test")
  end

  def sh(command)
    output = `#{command} 2>&1`
    raise "shell failed: #{command}\n#{output}" unless $?.success?

    output
  end
end
