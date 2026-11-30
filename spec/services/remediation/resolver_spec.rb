require "rails_helper"

RSpec.describe Remediation::Resolver do
  let(:job) { Factories.job }
  let(:workflow) { job.workflows.first }
  let(:step) { workflow.steps.first }

  describe "the resolution rule" do
    # step override -> template override -> step declaration -> problem default,
    # with the work definition gating declared recovery.
    it "prefers a step override over every later tier" do
      step.update!(details: step.details.to_h.merge("remediation" => "skip"))

      result = described_class.call(problem: Problem[:timeout], step: step, workflow: workflow)

      expect(result.action).to eq(:skip)
      expect(result.source).to eq(:step_override)
    end

    it "prefers a template override over the declaration and the default" do
      workflow.update!(chain_template: [ { "kind" => step.kind, "remediation" => "advance" } ])

      result = described_class.call(problem: Problem[:timeout], step: step, workflow: workflow)

      expect(result.action).to eq(:advance)
      expect(result.source).to eq(:template_override)
    end

    it "uses the step handler declaration before the problem default" do
      result = described_class.call(problem: Problem[:timeout], step: step, workflow: workflow)

      expect(result.source).to eq(:step_declaration)
      expect(result.action).to eq(:retry_step)
    end

    it "lets the work definition veto a declared recovery without replacing its action" do
      policy = instance_double("retry_policy", allows_recovery?: false)
      allow(WorkDefinitions).to receive(:for).with(workflow.trigger_kind)
        .and_return(instance_double("work_definition", retry_policy: policy))

      result = described_class.call(problem: Problem[:timeout], step: step, workflow: workflow)

      expect(result.action).to eq(:fail)
      expect(result.source).to eq(:work_definition)
    end

    it "falls back to the problem's own default" do
      result = described_class.call(problem: Problem[:rate_limited])

      expect(result.action).to eq(:defer)
      expect(result.source).to eq(:problem_default)
    end

    it "fails when there is no problem and no policy to ask" do
      result = described_class.call

      expect(result.action).to eq(:fail)
      expect(result.source).to eq(:problem_default)
    end
  end

  describe "work definition policies" do
    # WorkDefinitions.for builds a fresh object per call, so the double has to
    # be returned by that lookup rather than stubbed on one instance of it.
    def stub_policy(kind: workflow.trigger_kind, **answers)
      policy = instance_double("retry_policy", **answers)
      allow(WorkDefinitions).to receive(:for).with(kind).and_return(instance_double("work_definition", retry_policy: policy))
    end

    it "resumes the step for a policy that treats it as a continuation" do
      stub_policy(rebuild_unit?: false, continuation?: true, new_attempt?: false)

      expect(described_class.call(step: step, workflow: workflow).action).to eq(:resume_step)
    end

    it "rebuilds the unit for a merge-train shaped policy" do
      stub_policy(rebuild_unit?: true, continuation?: false, new_attempt?: true)

      expect(described_class.call(step: step, workflow: workflow).action).to eq(:rebuild_unit)
    end

    it "restarts the workflow when the policy wants a fresh attempt" do
      stub_policy(rebuild_unit?: false, continuation?: false, new_attempt?: true)

      expect(described_class.call(step: step, workflow: workflow).action).to eq(:restart_workflow)
    end

    it "gates the legacy unclassified answer through the work definition" do
      stub_policy(
        rebuild_unit?: false, continuation?: false, new_attempt?: true,
        allows_recovery?: false
      )

      result = described_class.call(step: step, workflow: workflow)

      expect(result).to have_attributes(action: :fail, source: :work_definition)
    end

    # A Workflow's trigger_kind can differ from the WorkUnit that actually
    # owns its retry policy (e.g. a `merge_train` trigger_kind Workflow that
    # is a member attempt owned by a `job_bundle` WorkUnit). The resolver must
    # ask the WorkUnit's kind first, matching what WorkEngine::RepairPlanner
    # relied on before this tier delegated to the resolver.
    it "prefers the owning WorkUnit's kind over the workflow's own trigger_kind" do
      allow(workflow).to receive(:work_unit).and_return(instance_double(WorkUnit, kind: "job_bundle"))
      stub_policy(kind: "job_bundle", rebuild_unit?: true, continuation?: false, new_attempt?: true)

      expect(described_class.call(step: step, workflow: workflow).action).to eq(:rebuild_unit)
    end

    it "still uses the declaration when the resolved work-definition kind is unknown" do
      allow(WorkDefinitions).to receive(:for).with(workflow.trigger_kind).and_raise(WorkDefinitions::UnknownKind)

      result = described_class.call(problem: Problem[:rate_limited], step: step, workflow: workflow)

      expect(result.action).to eq(:defer)
      expect(result.source).to eq(:step_declaration)
    end
  end

  # An override naming something outside the closed set is a bug in whatever
  # wrote it; abandoning the failure being handled would be worse than
  # ignoring it.
  it "ignores an unknown override and falls through" do
    step.update!(details: step.details.to_h.merge("remediation" => "improvise"))
    allow(Rails.logger).to receive(:warn)

    result = described_class.call(problem: Problem[:rate_limited], step: step, workflow: nil)

    expect(result.action).to eq(:defer)
    expect(Rails.logger).to have_received(:warn).with(/ignoring unknown step_override/)
  end
end
