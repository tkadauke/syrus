require "rails_helper"

RSpec.describe Workflow::TriggerKind do
  describe ".retry_label_for" do
    it "returns 'Retry landing step' for auto_merge" do
      expect(described_class.retry_label_for("auto_merge")).to eq("Retry landing step")
    end

    it "returns 'Retry rebase step' for rebase and stack_rebase" do
      expect(described_class.retry_label_for("rebase")).to eq("Retry rebase step")
      expect(described_class.retry_label_for("stack_rebase")).to eq("Retry rebase step")
    end

    it "returns 'Retry failed step' for standard implementation kinds" do
      %w[initial retry pr_comment chat_feedback ci_failure].each do |kind|
        expect(described_class.retry_label_for(kind)).to eq("Retry failed step")
      end
    end

    it "returns 'Rebuild merge train' for any merge_train retry" do
      expect(described_class.retry_label_for("merge_train", step_kind: "merge_train_land")).to eq("Rebuild merge train")
      expect(described_class.retry_label_for("merge_train", step_kind: "merge_train_build")).to eq("Rebuild merge train")
      expect(described_class.retry_label_for("merge_train")).to eq("Rebuild merge train")
    end

    it "falls back to 'Retry failed step' for unknown trigger kinds" do
      expect(described_class.retry_label_for("unknown_kind")).to eq("Retry failed step")
    end
  end

  describe ".feedback_kind_for" do
    it "returns :chat_feedback for chat_feedback trigger kind" do
      expect(described_class.feedback_kind_for("chat_feedback")).to eq(:chat_feedback)
    end

    it "returns :pr_comment for pr_comment trigger kind" do
      expect(described_class.feedback_kind_for("pr_comment")).to eq(:pr_comment)
    end

    it "returns nil for non-feedback trigger kinds" do
      %w[initial retry auto_merge rebase stack_rebase ci_failure merge_train].each do |kind|
        expect(described_class.feedback_kind_for(kind)).to be_nil
      end
    end

    it "returns nil for unknown trigger kinds" do
      expect(described_class.feedback_kind_for("unknown")).to be_nil
    end
  end

  describe ".feedback_values" do
    it "returns the current feedback trigger kinds" do
      expect(described_class.feedback_values).to include("pr_comment", "chat_feedback", "external_pr_feedback")
    end

    it "stays derived from feedback_kind so a new feedback kind is included automatically" do
      described_class.values.each do |kind|
        expect(described_class.feedback_values.include?(kind))
          .to eq(described_class.feedback_kind_for(kind).present?)
      end
    end
  end

  describe ".escalation_urgency_for" do
    it "returns declared urgency for workflow failure escalation" do
      expect(described_class.escalation_urgency_for("initial")).to eq("low")
      expect(described_class.escalation_urgency_for("retry")).to eq("low")
      expect(described_class.escalation_urgency_for("auto_merge")).to eq("urgent")
      expect(described_class.escalation_urgency_for("merge_train")).to eq("urgent")
      expect(described_class.escalation_urgency_for("main_branch_repair")).to eq("urgent")
    end

    it "defaults unspecified and unknown trigger kinds to normal urgency" do
      expect(described_class.escalation_urgency_for("pr_comment")).to eq("normal")
      expect(described_class.escalation_urgency_for("unknown")).to eq("normal")
    end
  end

  describe ".diff_review_version_label_for" do
    let_it_be(:job) { Factories.job }

    it "returns review-version-specific labels from the trigger registry" do
      expect(described_class.diff_review_version_label_for("initial", job: job)).to eq("Initial implementation")
      expect(described_class.diff_review_version_label_for("pr_comment", job: job)).to eq("PR comment follow-up")
      expect(described_class.diff_review_version_label_for("manual_agentic_run", job: job)).to eq("Manual run")
      expect(described_class.diff_review_version_label_for("rebase", job: job)).to eq("Rebase")
    end

    it "numbers chat feedback labels against existing diff review versions" do
      DiffReviewVersion.create!(
        job: job,
        version_index: 1,
        base_sha: "base-1",
        head_sha: "head-1",
        source_key: "existing",
        trigger_kind: "chat_feedback",
        label: "Chat feedback #1",
        files_snapshot: [],
        metadata: {}
      )

      expect(described_class.diff_review_version_label_for("chat_feedback", job: job)).to eq("Chat feedback #2")
    end

    it "humanizes unknown trigger kinds" do
      expect(described_class.diff_review_version_label_for("plugin_review", job: job)).to eq("Plugin review")
    end
  end

  describe ".owns_job_lifecycle?" do
    it "matches exactly the trigger kinds currently excluded from generic fail! propagation" do
      owning_kinds = (
        WorkDefinitions.landing_workflow_kinds +
        WorkDefinitions.lifecycle_managed_workflow_kinds +
        %w[coding_handoff local_mode_handoff external_pr_ingest]
      ).uniq

      described_class.values.each do |kind|
        expect(described_class.owns_job_lifecycle?(kind)).to eq(owning_kinds.include?(kind)),
          "expected owns_job_lifecycle?(#{kind.inspect}) to be #{owning_kinds.include?(kind)}"
      end
    end

    it "returns false for unknown trigger kinds" do
      expect(described_class.owns_job_lifecycle?("unknown")).to eq(false)
    end
  end

  describe "::ACTIVE_STATES" do
    it "is queued and running, shared with ChatFeedbackSubmission" do
      expect(described_class::ACTIVE_STATES).to eq(%w[queued running])
      expect(ChatFeedbackSubmission::ACTIVE_STATES).to equal(described_class::ACTIVE_STATES)
    end
  end

  describe ".implemented_state_compatible?" do
    let(:non_approval_blocking_kinds) { %w[rebase stack_rebase manual_visual_review manual_post_implementation_review visual_diff] }

    it "is true for maintenance/QA kinds that never change the diff under review" do
      non_approval_blocking_kinds.each do |kind|
        expect(described_class.implemented_state_compatible?(kind)).to be(true)
      end
    end

    it "keeps every built-in trigger kind classified, failing closed by default" do
      expect(described_class.values).to include(*non_approval_blocking_kinds)

      described_class.values.each do |kind|
        expect(described_class.implemented_state_compatible?(kind)).to eq(non_approval_blocking_kinds.include?(kind)),
          "expected implemented_state_compatible?(#{kind.inspect}) to be #{non_approval_blocking_kinds.include?(kind)}"
      end
    end

    it "is false for an unknown kind" do
      expect(described_class.implemented_state_compatible?("unknown_kind")).to be(false)
    end
  end

  describe ".builds_from_base?" do
    it "marks exactly the implementation attempts among the built-in kinds" do
      built_in = %w[initial retry base_refresh_retry pr_comment chat_feedback ci_failure rebase auto_merge merge_train]
      expect(built_in.select { |kind| described_class.builds_from_base?(kind) }).to eq(%w[initial retry base_refresh_retry])
    end

    it "is false for an unknown kind" do
      expect(described_class.builds_from_base?("unknown_kind")).to be(false)
    end
  end
end
