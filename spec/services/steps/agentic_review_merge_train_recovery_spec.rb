require "rails_helper"

RSpec.describe "agentic, review, and merge-train recovery families" do
  it "keeps author retries on the owning step and resumes only resumable interruptions" do
    handlers = %w[
      implement run_skill investigate respond analyze_and_fix landing_fix
      coding_handoff_fix local_mode_handoff_fix unland_conflict promotion_repair
      hotfix_sync_repair manual manual_agentic_run
    ].map { |kind| Step::Kind.handler_for(kind) }

    expect(handlers).to all(be < Steps::AgenticAuthor)
    expect(handlers.map { |handler| handler.recovery_for(:worker_died) })
      .to all(have_attributes(with: :retry_step, automatic: true, session: :fresh, target: :self))
    expect(Steps::Implement.recovery_for(:agent_gave_up_waiting))
      .to have_attributes(with: :resume_step, automatic: true, session: :resume, target: :self)
  end

  it "reruns reviewer run failures in place and makes an undersized panel operator-only" do
    reviewers = %w[adversarial_review security_review post_implementation_review review_panel_collect]
      .map { |kind| Step::Kind.handler_for(kind) }

    expect(reviewers).to all(be < Steps::ReviewGate)
    expect(reviewers.map { |handler| handler.recovery_for(:review_evidence_capture_failed) })
      .to all(have_attributes(with: :retry_step, automatic: true, session: :fresh, target: :self))

    panel = Steps::ReviewPanelCollect.recovery_for(:review_execution_unavailable)
    expect(panel).to have_attributes(with: :escalate, automatic: false, guidance: :none)
    expect(panel.copy).to include("headline" => "Configure reviewers")
  end

  it "gives review-budget exhaustion a distinct operator answer" do
    declaration = Steps::AdversarialReview.recovery_for(:required_review_budget_exhausted)

    expect(Problem::Kind.fetch(:required_review_budget_exhausted)).to have_attributes(
      scope: :workflow, default_remediation: :escalate
    )
    expect(declaration).to have_attributes(with: :escalate, automatic: false)
    expect(declaration.copy).to include("headline" => "Review budget exhausted")
  end

  it "requires operator review when a confirmed train member's head changes during build" do
    expect(Steps::MergeTrainBuild.recovery_for(:branch_diverged))
      .to have_attributes(with: :escalate, automatic: false, session: :fresh, target: :self, guidance: :none)
  end

  it "rebuilds the whole named train from every merge-train step family member" do
    handlers = %w[
      landing_fix merge_train_assemble merge_train_build merge_train_reconcile merge_train_agent
      merge_train_multisect_prepare merge_train_multisect_evaluate merge_train_multisect_collect
      merge_train_land merge_train_rebase merge_train_agent_rebase merge_train_land_after_rebase
      speculative_merge_train_build
    ].map { |kind| Step::Kind.handler_for(kind) }

    expect(handlers).to all(be < Steps::MergeTrainUnit)
    expect(handlers.map { |handler| handler.recovery_for(:merge_train_rebuild_required) })
      .to all(have_attributes(with: :rebuild_unit, automatic: false, target: :self))
    expect(Steps::MergeTrainLand.recovery_for(:merge_train_rebuild_required).copy)
      .to include("headline" => "Rebuild %{merge_train}",
                  "explanation" => "Rebuild the merge train and all of its member Jobs.")
  end

  it "declares fresh reruns for agentic submission steps that miss their required tool" do
    handlers = %w[submit_report summarize test_plan summarize_amend refresh_job_metadata]
      .map { |kind| Step::Kind.handler_for(kind) }

    expect(handlers.map { |handler| handler.recovery_for(:missing_required_tool_call) })
      .to all(have_attributes(with: :retry_step, automatic: true, session: :fresh, target: :self))
  end
end
