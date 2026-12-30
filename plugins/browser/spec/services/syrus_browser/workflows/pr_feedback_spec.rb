require "rails_helper"
require_relative "../../../support/browser_workflow_steps"

RSpec.describe Workflows::PrFeedback do
  include BrowserWorkflowSteps
  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:job) { Factories.job_record(user: user, repository: repository, state: "open") }

  before do
    allow(RepoAdversarialReviewPlan).to receive(:for_job).and_return(
      RepoAdversarialReviewPlan::Result.new(rounds: 0, source: "none", note: "disabled", criteria: [])
    )
    allow(SyrusBrowser::RepoVisualReviewPlan).to receive(:for_job).and_return(
      SyrusBrowser::RepoVisualReviewPlan::Result.new(enabled: false, rounds: 1, source: "none", note: "disabled")
    )
    allow(RepoGradeLoopPlan).to receive(:for_job).and_return(
      RepoGradeLoopPlan::Result.new(format_configured: true, generate_configured: true, graders_configured: true, source: ".syrus.yml", note: nil)
    )
  end

  it "materializes the standard chain" do
    workflow = described_class.instantiate(job: job)

    expect_workflow_steps(workflow, %w[ prepare respond format generate grader_fanout grader_collect dependency_audit dependency_audit_pr_comment summarize_amend refresh_job_metadata push ])
  end

  context "when formatters, generated, and grade are all unconfigured" do
    before do
      allow(RepoGradeLoopPlan).to receive(:for_job).and_return(
        RepoGradeLoopPlan::Result.new(format_configured: false, generate_configured: false, graders_configured: false, source: ".syrus.yml", note: nil)
      )
    end

    it "materializes a bare respond step with no format/generate/grader steps at all" do
      workflow = described_class.instantiate(job: job)

      expect_workflow_steps(workflow, %w[ prepare respond dependency_audit dependency_audit_pr_comment summarize_amend refresh_job_metadata push ])
    end
  end

  it "places metadata refresh after summarize_amend and before push" do
    workflow = described_class.instantiate(job: job)

    kinds = workflow.steps.order(:position).pluck(:kind)
    ordered = %w[grader_collect dependency_audit dependency_audit_pr_comment summarize_amend refresh_job_metadata push]
    expect(kinds.select { |kind| ordered.include?(kind) }).to eq(ordered)
  end

  context "when adversarial review is enabled" do
    before do
      allow(RepoAdversarialReviewPlan).to receive(:for_job).and_return(
        RepoAdversarialReviewPlan::Result.new(rounds: 1, source: ".syrus.yml", note: nil, criteria: [])
      )
    end

    it "inserts a review-first respond/adversarial_review loop before the grader retry chain, with no redundant respond" do
      workflow = described_class.instantiate(job: job)

      expect_workflow_steps(workflow, %w[ prepare respond adversarial_review format generate grader_fanout grader_collect dependency_audit dependency_audit_pr_comment summarize_amend refresh_job_metadata push ])
      expect(workflow.steps.where(kind: "respond").count).to eq(1)
    end

    it "gives the adversarial_review loop its own loop_id, separate from the bare leading respond" do
      workflow = described_class.instantiate(job: job)

      bare_respond = workflow.steps.find_by!(kind: "respond")
      review_step  = workflow.steps.find_by!(kind: "adversarial_review")

      expect(bare_respond.loop_id).to be_nil
      expect(review_step.loop_id).to be_present
    end

    it "uses a different loop_id for the adversarial loop vs the grader retry chain" do
      workflow = described_class.instantiate(job: job)

      review_step = workflow.steps.find_by!(kind: "adversarial_review")
      grader_step = workflow.steps.find_by!(kind: "grader_collect")

      expect(review_step.loop_id).to be_present
      expect(grader_step.loop_id).to be_present
      expect(review_step.loop_id).not_to eq(grader_step.loop_id)
    end
  end

  context "when visual review is enabled" do
    before do
      allow(SyrusBrowser::RepoVisualReviewPlan).to receive(:for_job).and_return(
        SyrusBrowser::RepoVisualReviewPlan::Result.new(enabled: true, rounds: 1, source: ".syrus.yml", note: nil)
      )
    end

    it "inserts a review-first respond/visual_review loop before the grader retry chain, with no redundant respond" do
      workflow = described_class.instantiate(job: job)

      expect_workflow_steps(workflow, %w[ prepare respond visual_review format generate grader_fanout grader_collect dependency_audit dependency_audit_pr_comment summarize_amend refresh_job_metadata push ])
      expect(workflow.steps.where(kind: "respond").count).to eq(1)
    end

    it "uses a different loop_id for the visual review loop vs the grader retry chain" do
      workflow = described_class.instantiate(job: job)

      review_step = workflow.steps.find_by!(kind: "visual_review")
      grader_step = workflow.steps.find_by!(kind: "grader_collect")

      expect(review_step.loop_id).to be_present
      expect(grader_step.loop_id).to be_present
      expect(review_step.loop_id).not_to eq(grader_step.loop_id)
    end
  end
end
