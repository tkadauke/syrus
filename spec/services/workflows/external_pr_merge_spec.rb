require "rails_helper"

RSpec.describe Workflows::ExternalPrMerge do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", auto_merge_enabled: true) }
  let_it_be(:job) do
    Factories.job(
      user: user,
      owner_user: user,
      repository: repository,
      kind: "external_pr",
      issue_number: nil,
      external_pr_number: 99,
      state: "implemented"
    )
  end
  let(:pr_url) { "https://api.github.com/repos/#{repository.slug}/pulls/#{job.external_pr_number}" }
  let(:reviews_url) { "#{pr_url}/reviews" }

  def stub_pr(is_fork: false)
    head_repo = is_fork ? "contributor/widgets" : repository.slug
    pr = { head: { repo: { full_name: head_repo }, ref: "feature", sha: "abc123" } }
    stub_request(:get, pr_url).to_return(body: pr.to_json, headers: { "Content-Type" => "application/json" })
  end

  before do
    stub_pr(is_fork: true)
    stub_request(:post, reviews_url).to_return(status: 201, body: "{}", headers: { "Content-Type" => "application/json" })
  end

  it "materializes the step chain with prepare but without push" do
    workflow = described_class.instantiate(job: job)

    expect(workflow.steps.order(:position).pluck(:kind)).to eq(
      %w[mergeability_preflight prepare grader_fanout grader_collect external_pr_merge]
    )
  end

  it "materializes a landing_fix retry loop for same-repository external PRs" do
    stub_pr(is_fork: false)

    workflow = described_class.instantiate(job: job)

    expect(workflow.steps.order(:position).pluck(:kind)).to eq(
      %w[mergeability_preflight prepare grader_fanout grader_collect external_pr_merge]
    )
    expect(workflow.steps.where.not(loop_id: nil).pluck(:kind)).to eq(%w[grader_fanout grader_collect])
    expect(workflow.chain_template).to include(
      hash_including(
        "type" => "retry_until",
        "repair" => %w[landing_fix],
        "check" => %w[grader_fanout grader_collect]
      )
    )
  end

  it "uses a check-only chain for fork external PRs" do
    stub_pr(is_fork: true)

    workflow = described_class.instantiate(job: job)

    expect(workflow.steps.where.not(loop_id: nil)).to be_empty
    expect(workflow.chain_template).to eq([
      { "type" => "step", "kind" => "mergeability_preflight" },
      { "type" => "step", "kind" => "prepare" },
      { "type" => "step", "kind" => "grader_fanout" },
      { "type" => "step", "kind" => "grader_collect" },
      { "type" => "step", "kind" => "external_pr_merge" }
    ])
  end

  it "uses the external_pr_merge trigger kind" do
    workflow = described_class.instantiate(job: job)

    expect(workflow.trigger_kind).to eq("external_pr_merge")
  end

  it "enqueues on the merges queue" do
    expect(described_class.queue_name).to eq(:merges)
  end

  describe "after_cancel" do
    let(:workflow) do
      job.approve!(via: "operator")
      job.start_landing!
      job.save!
      described_class.instantiate(job: job).tap { |w| w.update!(state: "cancelled") }
    end

    it "reverts the job to implemented" do
      described_class.after_cancel(workflow)

      expect(job.reload).to have_attributes(state: "implemented", landing_failure_code: LandingFailureCode::ATTRIBUTABLE_FAILURE)
    end

    it "cleans up the workspace when no landing_fix repair succeeded" do
      workflow.steps.where(state: "queued").update_all(state: "cancelled")
      workspace = WorkflowWorkspace.path_for(workflow)
      workspace.mkpath

      described_class.after_cancel(workflow)

      expect(workspace).not_to exist
    end

    it "keeps the workspace when a landing_fix repair succeeded" do
      Step.create!(workflow: workflow, kind: "landing_fix", position: 99, state: "succeeded")
      workflow.steps.where(state: "queued").update_all(state: "cancelled")
      workspace = WorkflowWorkspace.path_for(workflow)
      workspace.mkpath

      described_class.after_cancel(workflow)

      expect(workspace).to exist
    end

    it "leaves non-landing jobs unchanged" do
      job.update_columns(state: "approved")
      non_landing_workflow = described_class.instantiate(job: job)
      non_landing_workflow.update!(state: "cancelled")

      expect { described_class.after_cancel(non_landing_workflow) }.not_to change { job.reload.attributes.slice("state", "landing_failure_code", "landing_failure_reason") }
    end
  end

  describe "after_fail" do
    let(:workflow) do
      job.approve!(via: "operator")
      job.start_landing!
      job.save!
      described_class.instantiate(job: job).tap { |w| w.update!(state: "failed") }
    end

    it "reverts the job to implemented" do
      described_class.after_fail(workflow)

      expect(job.reload).to have_attributes(state: "implemented", landing_failure_reason: be_present)
    end

    it "cleans up the workspace when no landing_fix repair succeeded" do
      workflow.steps.where(state: "queued").update_all(state: "cancelled")
      workspace = WorkflowWorkspace.path_for(workflow)
      workspace.mkpath

      described_class.after_fail(workflow)

      expect(workspace).not_to exist
    end

    it "keeps the workspace when a landing_fix repair succeeded" do
      Step.create!(workflow: workflow, kind: "landing_fix", position: 99, state: "succeeded")
      workflow.steps.where(state: "queued").update_all(state: "cancelled")
      workspace = WorkflowWorkspace.path_for(workflow)
      workspace.mkpath

      described_class.after_fail(workflow)

      expect(workspace).to exist
    end

    it "leaves non-landing jobs unchanged" do
      job.update_columns(state: "approved")
      non_landing_workflow = described_class.instantiate(job: job)
      non_landing_workflow.update!(state: "failed")

      expect { described_class.after_fail(non_landing_workflow) }.not_to change { job.reload.attributes.slice("state", "landing_failure_code", "landing_failure_reason") }
    end

    context "when graders failed" do
      before do
        grader_step = workflow.steps.create!(
          kind: "grader",
          state: "failed",
          position: 99,
          details: { "name" => "rspec", "required" => true }
        )
        workflow.steps.create!(
          kind: "grader_collect",
          state: "failed",
          position: 100
        )
      end

      it "posts a REQUEST_CHANGES review on a fork PR" do
        stub_pr(is_fork: true)

        described_class.after_fail(workflow)

        expect(WebMock).to have_requested(:post, reviews_url).with(body: hash_including("event" => "REQUEST_CHANGES"))
      end

      it "posts a REQUEST_CHANGES review on a same-repo PR" do
        stub_pr(is_fork: false)

        described_class.after_fail(workflow)

        expect(WebMock).to have_requested(:post, reviews_url).with(body: hash_including("event" => "REQUEST_CHANGES"))
      end

      it "includes failed grader names in the review body" do
        stub_pr

        described_class.after_fail(workflow)

        expect(WebMock).to have_requested(:post, reviews_url).with(body: hash_including("body" => /rspec/))
      end

      # Regression: a same-repository PR whose first grading pass failed and
      # whose landing_fix repair pass went green still got a review asking its
      # (bot) author to fix the checks, which then held it forever.
      it "does not post a review when a later repaired grading pass succeeded" do
        workflow.steps.create!(kind: "landing_fix", state: "succeeded", position: 101)
        workflow.steps.create!(kind: "grader_collect", state: "succeeded", position: 102)
        stub_pr(is_fork: false)

        described_class.after_fail(workflow)

        expect(WebMock).not_to have_requested(:post, reviews_url)
      end

      it "returns the job to implemented even when the PR lookup fails" do
        stub_request(:get, pr_url).to_timeout

        described_class.after_fail(workflow)

        expect(job.reload).to be_implemented
      end
    end

    context "when graders did not fail (e.g. ExternalPrMerge step failed)" do
      it "does not post a review" do
        described_class.after_fail(workflow)

        expect(WebMock).not_to have_requested(:post, reviews_url)
      end
    end
  end

  describe "after_success" do
    it "triggers the landing queue to process the next job" do
      workflow = described_class.instantiate(job: job)
      workflow.update!(state: "succeeded")

      expect { described_class.after_success(workflow) }.to have_enqueued_job(LandingQueueProcessorJob)
    end

    it "checks for a continuous-deploy trigger on the Job's repository" do
      workflow = described_class.instantiate(job: job)
      workflow.update!(state: "succeeded")

      stub_repository_content(repository, files: { SyrusYml::CONFIG_FILE => "deploy:\n  run: bin/deploy\n  mode: continuous\n" })

      expect { described_class.after_success(workflow) }.to have_enqueued_job(MaybeDeployJob).with(repository.id)
    end
  end
end
