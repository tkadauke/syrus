require "rails_helper"

# The fixture exhausts the pure facts read by Recovery's rejection and final
# publication decisions. Git topology and candidate construction are supplied
# as those facts; the real Recovery entry points, RefPolicy, and Ledger run.
RSpec.describe "PushProtectionRecovery model conformance" do
  cases = FormalConformance.cases("push_protection_recovery")

  let(:job) { double(id: 17, branch_name: "syrus/owned") }
  let(:workflow) do
    artifact = {}
    double(job:, job_id: 17, id: 23, artifact: artifact).tap do |value|
      allow(value).to receive(:artifact) { artifact }
      allow(value).to receive(:set_artifact!) { |_key, data| artifact.replace(data) }
    end
  end
  let(:repo) { double(head: "head-sha") }
  let(:ledger) { PushProtection::Ledger.for(workflow) }
  let(:recovery) do
    described_class = PushProtection::Recovery
    described_class.allocate.tap do |value|
      value.instance_variable_set(:@workflow, workflow)
      value.instance_variable_set(:@branch, job.branch_name)
      value.instance_variable_set(:@repo, repo)
      value.instance_variable_set(:@ledger, ledger)
    end
  end
  let(:candidate) do
    PushProtection::Candidate::Result.new(
      sha: "candidate", rejected_head: "head-sha", rejected_range: [ "head-sha" ], bundle_path: "/tmp/rejected.bundle",
      baseline: {}, metadata: {}
    )
  end

  it "covers every combination of the modeled inputs" do
    expect_input_coverage(cases, flags: %w[publish owns_ref already_rejected attempts_exhausted anchor_available upstream_contaminated])
  end

  cases.each do |example|
    publish, owns_ref, rejected, exhausted, anchor, upstream = example.values_at(
      "publish", "owns_ref", "already_rejected", "attempts_exhausted", "anchor_available", "upstream_contaminated"
    )

    it "#{publish ? 'publishes' : 'recovers'} owned=#{owns_ref} rejected=#{rejected} exhausted=#{exhausted} anchor=#{anchor} upstream=#{upstream}" do
      ref = owns_ref ? "refs/heads/#{job.branch_name}" : "refs/heads/syrus/another-job"
      error = double(ref:, findings: [], finding_paths: [], commit_shas: [], message: "rejected")
      allow(ledger).to receive(:attempts_exhausted?).and_return(exhausted)
      ledger.update!("ref" => ref, "rejected_shas" => (rejected ? [ "head-sha" ] : []))

      decision = if publish
        pushed = false
        begin
          recovery.publish! { pushed = true }
          pushed ? "push" : "refuse"
        rescue ArgumentError
          "refuse"
        end
      else
        allow(recovery).to receive(:resolve_anchor).and_return(anchor ? "anchor-sha" : nil)
        allow(recovery).to receive(:upstream_contaminated?).and_return(upstream)
        allow(recovery).to receive(:allowed_paths_for).and_return([])
        allow(recovery).to receive(:originating_job_ids).and_return([ job.id ])
        allow(recovery).to receive(:route_to_originating_jobs!)
        allow(PushProtection::Candidate).to receive(:new).and_return(double(prepare!: candidate))

        recovery.handle_rejection!(error).kind.to_s.sub("upstream_contaminated", "upstream")
      end

      expect(decision).to eq(example.fetch("decision"))
    end
  end
end
