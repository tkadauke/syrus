require "rails_helper"

RSpec.describe Workflow::TriggerKind do
  it "is the canonical source for Workflow and Run trigger validation values" do
    # There used to be three load-time copies of this table (Workflow::TRIGGER_KINDS,
    # Run::TRIGGER_KINDS, Workflows::REGISTRY). Each froze whatever plugin set
    # happened to be enabled when the constant autoloaded, so a plugin enabled
    # afterwards never appeared. Validation and every consumer resolve through
    # the registry per call now; this asserts the model validations agree.
    records = [ Workflow, Run ].map { |model| model.new(job: Factories.job_record) }
    provider = Class.new do
      include Syrus::Plugin::WorkflowKinds

      def self.trigger_kinds
        [ { kind: "late_trigger", template: "Initial", label: "Late trigger", style: "bg-gray-100",
            retry_label: nil, feedback_kind: nil, runtime_role: "infrastructure" } ]
      end
    end
    Syrus::PluginRegistry.register(
      name: "late_trigger_plugin", version: "1.0.0", default_enabled: true, disableable: true,
      experimental: false, requires_syrus: nil, provides: { workflow_kinds: provider }
    )
    expect(described_class.values).to include("late_trigger")
    records.each do |record|
      described_class.values.each do |kind|
        record.trigger_kind = kind
        record.validate
        expect(record.errors[:trigger_kind]).to be_empty, "#{record.class} rejects registered trigger #{kind}"
      end
      record.trigger_kind = "unregistered_trigger"
      record.validate
      expect(record.errors.where(:trigger_kind, :inclusion)).to be_present
    end
  end

  it "has a label, style, and loadable template for every trigger kind" do
    described_class.values.each do |kind|
      entry = described_class.fetch(kind)

      expect(entry.label).to be_present, "expected #{kind} to have a label"
      expect(entry.style).to be_present, "expected #{kind} to have a style"
      expect(entry.template_class).to be < Workflows::Base
      expect(described_class::RUNTIME_ROLES).to include(entry.runtime_role), "expected #{kind} to have a valid runtime role"
    end
  end

  it "classifies trigger kinds by runtime role deliberately" do
    described_class::RUNTIME_ROLES.each do |role|
      expected = described_class.values.select { |kind| described_class.fetch(kind).runtime_role == role }
      expect(described_class.runtime_role_values(role)).to match_array(expected)
    end

    expect(described_class.runtime_role_values("first_class")).to include(
      "initial",
      "pr_comment",
      "chat_feedback",
      "ci_failure",
      "rebase",
      "stack_rebase",
      "promotion",
      "hotfix_sync",
      "upstream_export",
      "auto_merge",
      "external_pr_merge",
      "merge_train",
      "base_refresh_retry",
      "retry",
      "manual_visual_review",
      "manual_post_implementation_review",
      "manual",
      "resume",
      "coding_handoff",
      "local_mode_handoff",
      "main_branch_repair",
      "manual_agentic_run",
      "break_glass_repair",
      "external_pr_ingest",
      "external_pr_feedback",
      "skill",
      "deploy",
      "investigation",
      "unland"
    )
    expect(described_class.runtime_role_values("child")).to include("landing_validation", "merge_train_validation", "visual_diff")
    expect(described_class.runtime_role_values("infrastructure")).to include("main_grader")
    expect(described_class.runtime_role_values("legacy")).to include("replay")
  end

  it "gives newer workflow triggers deliberate product copy" do
    expect(described_class.label_for("auto_merge")).to eq("Auto-merge")
    expect(described_class.style_for("auto_merge")).to eq("bg-green-100 text-green-700")
    expect(described_class.label_for("chat_feedback")).to eq("Chat feedback")
    expect(described_class.style_for("chat_feedback")).to eq("bg-indigo-100 text-indigo-700")
  end
end
