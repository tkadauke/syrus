require "rails_helper"
require "open3"
require "tmpdir"

RSpec.describe Steps::SecurityReview do
  let_it_be(:job) { Factories.job(issue_title: "Secure change", issue_body: "Add a protected endpoint.") }
  let(:workflow) { job.latest_workflow }
  let(:implement_step) { workflow.steps.find_by!(kind: "implement") }
  let(:review_step) { Step.create!(workflow: workflow, kind: "security_review", position: 100, iteration: 1, loop_id: "security-loop") }
  let(:run) { Run.create!(job: job, step: review_step, trigger_kind: "initial", agent_provider: "codex", model: "gpt-pinned") }
  let(:handler) { described_class.new(run) }
  let(:repo) { Pathname.new(Dir.mktmpdir("security-review-spec")) }
  let(:workspace) do
    prepared_step_workspace(workflow, setup: true, path: repo, base_ref: "origin/main", ensure_commits_present!: [])
  end

  def git(*args)
    out, status = Open3.capture2e("git", *args, chdir: repo.to_s)
    raise "git #{args.join(' ')} failed: #{out}" unless status.success?

    out.strip
  end

  def commit_file(path, content, message)
    repo.join(path).dirname.mkpath
    repo.join(path).write(content)
    git("add", path)
    git("commit", "-q", "-m", message)
    git("rev-parse", "HEAD")
  end

  # main at `base`, the Job's branch with one commit per implement iteration.
  def build_repository!
    git("init", "-q", "-b", "main")
    git("config", "user.email", "spec@example.com")
    git("config", "user.name", "Spec")
    @base_sha = commit_file("README.md", "base\n", "base")
    git("update-ref", "refs/remotes/origin/main", @base_sha)
    git("checkout", "-q", "-b", "syrus/feature")
    @iteration_shas = [
      commit_file("app/endpoint.rb", "def endpoint; end\n", "implement"),
      commit_file("app/auth.rb", "def authorize!; end\n", "repair adversarial finding 1"),
      commit_file("app/token.rb", "TOKEN_TTL = 60\n", "repair adversarial finding 2")
    ]
  end

  # One succeeded implement Run per iteration, each with the delta since the
  # previous one, the way the adversarial loop's repairs record them.
  def record_implement_iterations!
    implement_step.update!(state: "succeeded")
    previous = @base_sha
    @iteration_shas.each_with_index do |sha, index|
      step = index.zero? ? implement_step : Step.create!(workflow: workflow, kind: "implement", position: 50 + index, state: "succeeded")
      step.runs.create!(job: job, trigger_kind: "initial", state: "succeeded",
        base_sha: previous, head_sha: sha, step_agent_diff: git("diff", "#{previous}...#{sha}"))
      previous = sha
    end
  end

  before do
    build_repository!
    record_implement_iterations!
    review_step.update!(details: { "reviewed_head_sha" => @iteration_shas.last })
    allow(handler).to receive(:workspace).and_return(workspace)
    allow(App::SecurityReviewProjects).to receive(:call).and_return(
      App::AdversarialReviewProjects::Result.new(projects: [])
    )
  end

  after { FileUtils.rm_rf(repo) }

  def start_review
    allow(handler).to receive(:run_agent) { |prompt:, **| throw :review_started, prompt }
    catch(:review_started) { handler.call }
  end

  it "runs a read-only security reviewer and requires its dedicated MCP submission" do
    allow(ReviewEvidence::Capture).to receive(:call)
    expect(handler).to receive(:run_agent) do |prompt:, required_mcp_tools:, disallowed_tools:, **|
      expect(prompt).to include("security_review", "authentication and authorization", "submit_security_review")
      expect(required_mcp_tools).to eq(%w[submit_security_review])
      expect(disallowed_tools).to include("ReportFindings")
      workflow.set_artifact!("security_review_iterations", [ { "verdict" => "approved" } ])
    end

    handler.call
  end

  # Regression: the security review took the latest implement Run's base, so
  # after adversarial repairs it reviewed (and froze evidence for) only the
  # last repair's delta; code from earlier iterations was never
  # security-reviewed.
  describe "after a multi-iteration adversarial loop" do
    it "freezes evidence for the whole change from the merge base to the reviewed head" do
      start_review
      evidence = run.reload.review_evidence

      whole_change, = Open3.capture2("git", "diff", "--no-ext-diff", "--binary", "#{@base_sha}...#{@iteration_shas.last}", chdir: repo.to_s)
      expect(whole_change).to include("app/endpoint.rb", "app/auth.rb", "app/token.rb")
      expect(evidence).to have_attributes(
        review_kind: "security",
        reviewed_base_sha: @base_sha,
        reviewed_head_sha: @iteration_shas.last,
        canonical_diff_sha256: Digest::SHA256.hexdigest(whole_change)
      )
    end

    it "lists every iteration's files in the reviewer prompt and diffs from the merge base" do
      allow(ReviewEvidence::Capture).to receive(:call)

      prompt = start_review

      expect(prompt).to include("app/endpoint.rb", "app/auth.rb", "app/token.rb")
      expect(prompt).to include("git diff #{@base_sha}...HEAD -- <path>")
      expect(prompt).to include("Changed files in the whole change")
    end

    it "takes the merge base when the target branch has moved on since the branch left it" do
      git("checkout", "-q", "main")
      moved = commit_file("unrelated.rb", "x\n", "main moves on")
      git("update-ref", "refs/remotes/origin/main", moved)
      git("checkout", "-q", "syrus/feature")

      prompt = start_review
      expect(run.reload.review_evidence.reviewed_base_sha).to eq(@base_sha)
      expect(prompt).not_to include("unrelated.rb")
    end

    it "takes the merge base with the stack parent's branch for a stacked Job" do
      git("checkout", "-q", "-b", "syrus/parent", @base_sha)
      parent_head = commit_file("app/parent.rb", "parent\n", "parent change")
      git("checkout", "-q", "syrus/feature")
      git("rebase", "-q", "--onto", parent_head, @base_sha)
      head = git("rev-parse", "HEAD")
      git("update-ref", "refs/remotes/origin/syrus/parent", parent_head)
      review_step.update!(details: { "reviewed_head_sha" => head })
      allow(workspace).to receive(:base_ref).and_return("origin/syrus/parent")

      diff = start_review
      expect(run.reload.review_evidence.reviewed_base_sha).to eq(parent_head)
      expect(diff).to include("app/endpoint.rb", "app/token.rb")
      expect(diff).not_to include("app/parent.rb")
    end

    it "makes the reviewed head present before deriving the base from it" do
      Dir.mktmpdir do |checkout|
        runner = GitRunner.new
        runner.run("init", "-q", chdir: checkout)
        runner.run("fetch", repo.to_s, "main:refs/remotes/origin/main", chdir: checkout)
        allow(workspace).to receive(:path).and_return(Pathname.new(checkout))
        allow(workspace).to receive(:ensure_commits_present!) do |refs|
          if refs.include?(@iteration_shas.last)
            runner.run("fetch", repo.to_s, "syrus/feature", chdir: checkout)
            runner.run("checkout", "--detach", "FETCH_HEAD", chdir: checkout)
          end
          []
        end

        start_review

        expect(run.reload.review_evidence).to have_attributes(reviewed_head_sha: @iteration_shas.last, reviewed_base_sha: @base_sha)
        expect(workspace).to have_received(:ensure_commits_present!).with([ @base_sha ])
      end
    end
  end

  it "augments the security prompt with only the selected reviewer's protected context" do
    context = Object.new
    reviewer = double("coworker reviewer")
    evidence = ReviewEvidence::Capture.call(run: run, workspace_path: repo, review_kind: "security", base_ref: @base_sha)
    allow(evidence).to receive(:reviewer).and_return(reviewer)
    allow(run).to receive(:review_evidence).and_return(evidence)
    allow(reviewer).to receive(:prepare_review_context!)
      .with(run:, evidence:, criteria: []).and_return(context)
    allow(reviewer).to receive(:review_context_prompt).with(context).and_return("protected reviewer memory")

    prompt = start_review

    expect(prompt).to include("submit_security_review", "protected reviewer memory")
  end

  it "resumes only a prior security reviewer in the same loop" do
    review_step.update!(state: "succeeded")
    run.update!(state: "succeeded")
    ProviderSession.create!(resumable: run, provider: "codex", session_id: "security-session", transcript_jsonl: "{}\n")
    next_step = Step.create!(workflow: workflow, kind: "security_review", position: 101, iteration: 2, loop_id: "security-loop")
    next_run = next_step.runs.create!(job: job, trigger_kind: "initial", agent_provider: "codex", prompt: "Continue review")
    next_handler = described_class.new(next_run)
    allow(next_handler).to receive(:workspace).and_return(workspace)
    allow(ReviewEvidence::Capture).to receive(:call)
    allow_any_instance_of(AgentProviders.for("codex")).to receive(:invoke) do |_, resume_session_id:, **|
      throw :session, resume_session_id
    end

    expect { next_handler.call }.to throw_symbol(:session, "security-session")
  end
end
