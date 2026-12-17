require "rails_helper"

# When git cannot say whether a member's recorded commit is in what landed
# (the object is missing on this worker), the land step falls back to the
# build-time LandedCommit row this workflow wrote. After a merge-train rebase
# that row names the pre-rebase commit, which the rebase can have dropped
# (formal/SyrusModel/RebasedMembers.lean, indeterminate_build_evidence_counterexample).
RSpec.describe Steps::MergeTrainLand, "build-time evidence" do
  let(:job) { Factories.job_record }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "merge_train") }
  let(:handler) do
    step = Step.create!(workflow: workflow, kind: "merge_train_land", position: 0)
    described_class.new(Run.create!(job: job, step: step, trigger_kind: "merge_train"))
  end
  let!(:row) { workflow && LandedCommit.create!(landable: job, sha: "recorded-sha", kind: "implementation", position: 0) }

  before { allow(handler).to receive(:log) }

  it "trusts this workflow's own build record when the train was not rebased" do
    expect(handler.send(:trust_recent_build_evidence?, job, row)).to be(true)
  end

  it "does not trust it once the train was rebased after its build" do
    workflow.set_artifact!("merge_train_rebase_new_base_sha", "new-base")

    expect(handler.send(:trust_recent_build_evidence?, job, row)).to be(false)
  end

  it "leaves a member of a rebased train unverified when ancestry cannot be answered and nothing else proves it landed" do
    workflow.set_artifact!("merge_train_rebase_new_base_sha", "new-base")
    allow(handler).to receive(:ancestor_of_integration).and_return(:indeterminate)
    allow(handler).to receive(:patch_equivalent_on_landed_base?).and_return(false)

    expect(handler.send(:member_landed?, job, "integration-sha", train: nil, client: nil)).to be(false)
  end
end
