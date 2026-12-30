require "rails_helper"
require "tmpdir"
require_relative "../../support/review_plan_comments"

RSpec.describe ReviewPlanning::Step do
  include ReviewPlanComments

  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job(repository: repository) }
  # Opt in on the default branch, independently of the runtime workspace.
  let(:workflow) do
    stub_repository_content(repository, files: { ".syrus.yml" => "review_plan: true\n" })
    Workflows::Initial.instantiate(job: job)
  end
  let(:implement_step) { workflow.steps.find_by!(kind: "implement") }
  let!(:implement_run) do
    Factories.run(job: job, step: implement_step, trigger_kind: "initial", state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
  end
  let(:review_plan_step) { workflow.steps.find_by!(kind: "review_plan") }
  let(:run) do
    Factories.run(job: job, step: review_plan_step, trigger_kind: "initial").tap { |r| r.start!; r.save! }
  end
  let(:handler) { described_class.new(run) }

  around do |example|
    Dir.mktmpdir("syrus-review-plan") do |dir|
      @ws_path = Pathname.new(dir)
      example.run
    end
  end

  before do
    allow(WorkflowWorkspace).to receive(:path_for).and_call_original
    allow(WorkflowWorkspace).to receive(:path_for).with(workflow).and_return(@ws_path)
    # The checkout already exists in the temporary directory.
    allow(WorkflowWorkspace).to receive(:new).and_wrap_original do |build, *args, **options|
      build.call(*args, **options).tap do |workspace|
        allow(workspace).to receive(:setup).and_return(true) if workspace.path == @ws_path
      end
    end
  end

  def write_syrus_yml(content)
    @ws_path.join(".syrus.yml").write(content)
  end

  context "when the workflow did not open a pull request" do
    before { write_syrus_yml("review_plan: true\n") }

    it "skips without invoking the agent" do
      workflow.steps.where(kind: "pr_open").destroy_all

      expect(handler).not_to receive(:run_agent)
      handler.call
    end
  end

  context "when review_plan is not configured" do
    it "no-ops without invoking the agent when .syrus.yml is absent" do
      expect(handler).not_to receive(:run_agent)

      handler.call
    end

    it "no-ops when .syrus.yml exists but review_plan is false" do
      write_syrus_yml("review_plan: false\n")

      expect(handler).not_to receive(:run_agent)
      handler.call
    end

    it "no-ops when .syrus.yml fails to parse" do
      write_syrus_yml("review_plan: [\n")

      expect(handler).not_to receive(:run_agent)
      expect { handler.call }.not_to raise_error
    end
  end

  context "when review_plan is enabled" do
    before { write_syrus_yml("review_plan: true\n") }

    it "skips the agent call when the artifact already exists" do
      workflow.set_artifact!("review_plan", { "items" => [], "summary" => nil })

      expect(handler).not_to receive(:run_agent)
      handler.call
    end

    it "sets the review-plan prompt and invokes the agent with a short turn budget" do
      expect(handler).to receive(:run_agent) do |prompt:, max_turns:, required_mcp_tools:, **|
        expect(prompt).to include("submit_review_plan")
        expect(max_turns).to eq(described_class::REVIEW_PLAN_TURN_BUDGET)
        expect(required_mcp_tools).to eq(%w[submit_review_plan])
        workflow.set_artifact!("review_plan", { "items" => [], "summary" => nil })
      end

      handler.call

      expect(run.reload.prompt).to include("submit_review_plan")
    end

    it "posts a PR comment when the agent submits review items" do
      job.update!(pr_number: 42)
      posted = stub_comments

      allow(handler).to receive(:run_agent) do
        workflow.set_artifact!("review_plan", {
          "items" => [ { "file" => "app/models/user.rb", "line" => 10, "note" => "Tricky retry logic." } ],
          "summary" => nil
        })
      end

      handler.call

      expect(posted.sole.fetch(:body)).to include("app/models/user.rb:10", "Tricky retry logic.")
    end

    it "updates an existing review-plan comment instead of creating a new one" do
      job.update!(pr_number: 42)
      posted = stub_comments(existing: true)

      allow(handler).to receive(:run_agent) do
        workflow.set_artifact!("review_plan", {
          "items" => [ { "file" => "app/models/user.rb", "line" => 10, "note" => "Tricky retry logic." } ],
          "summary" => nil
        })
      end

      handler.call

      expect(posted.sole).to include(id: 777, body: a_string_including("app/models/user.rb:10", "Tricky retry logic."))
    end

    it "does not post a comment when the agent submits no items" do
      job.update!(pr_number: 42)
      stub_comments

      allow(handler).to receive(:run_agent) do
        workflow.set_artifact!("review_plan", { "items" => [], "summary" => nil })
      end

      handler.call

      expect(WebMock).not_to have_requested(:any, %r{\Ahttps://api.github.com/repos/#{Regexp.escape(repository.slug)}/issues/.*/comments})
    end

    it "does not post a comment when the job has no PR number" do
      stub_comments

      allow(handler).to receive(:run_agent) do
        workflow.set_artifact!("review_plan", {
          "items" => [ { "file" => "app.rb", "line" => nil, "note" => "Check this." } ],
          "summary" => nil
        })
      end

      handler.call

      expect(WebMock).not_to have_requested(:any, %r{\Ahttps://api.github.com/repos/#{Regexp.escape(repository.slug)}/issues/.*/comments})
    end

    it "swallows StepFailed and does not raise when the agent never calls submit_review_plan" do
      allow(handler).to receive(:run_agent)

      expect { handler.call }.not_to raise_error
      expect(workflow.reload.artifact("review_plan")).to be_nil
    end

    it "swallows StepFailed and does not raise when run_agent errors" do
      allow(handler).to receive(:run_agent).and_raise(Steps::Base::StepFailed, "agent reported error")

      expect { handler.call }.not_to raise_error
    end

    it "swallows a GitHub API failure while posting the comment" do
      job.update!(pr_number: 42)
      posted = stub_comments(unavailable: true)

      allow(handler).to receive(:run_agent) do
        workflow.set_artifact!("review_plan", {
          "items" => [ { "file" => "app.rb", "line" => nil, "note" => "Check this." } ],
          "summary" => nil
        })
      end

      expect { handler.call }.not_to raise_error
      expect(posted.sole.fetch(:body)).to include("Check this.")
    end

    it "resumes from the succeeded implement session" do
      ProviderSession.create!(resumable: implement_run, session_id: "implement-thread", transcript_jsonl: "{}\n")

      provider = AgentProviders.for(run.agent_provider.presence || workflow.agent_provider)
      allow(provider).to receive(:new).and_wrap_original do |build, **options|
        build.call(**options).tap do |adapter|
          allow(adapter).to receive(:run).and_raise(Steps::Base::StepFailed, "agent stopped")
        end
      end

      handler.call

      expect(provider).to have_received(:new).with(hash_including(run:, parent_session_id: "implement-thread"))
    end
  end
end
