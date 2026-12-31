require "rails_helper"

RSpec.describe RefMovementActions::SendJobUpstream do
  let_it_be(:user) { Factories.user }
  let_it_be(:canonical) { Factories.repository(user: user, default_branch: "main") }
  let_it_be(:fork_repo) { Factories.repository(user: user, default_branch: "main", upstream_repository: canonical) }
  let_it_be(:job) { Factories.job_record(user: user, repository: fork_repo, issue_number: 1, state: "approved", branch_name: "syrus/issue-1") }
  include_context "delivery repositories"

  def configure_export(branch: "main", enabled: true)
    write_bare_clone(canonical, syrus_yml: <<~YAML)
      delivery:
        tracks:
          default:
            branch: #{branch}
    YAML
    write_bare_clone(fork_repo, syrus_yml: <<~YAML)
      delivery:
        upstream_export:
          enabled: #{enabled}
        ref_movement_actions:
          send_job_upstream:
            enabled: true
            source: { kind: job_branch }
            target: { kind: upstream_intake }
            mode: manual_pr
            grade_phases: [promotion]
    YAML
  end

  describe "#available?" do
    it "requires a job" do
      available, reason = described_class.new.available?(repository: fork_repo, job: nil)

      expect(available).to be(false)
      expect(reason).to include("job is required")
    end

    it "requires upstream_export to be enabled" do
      configure_export(enabled: false)

      available, reason = described_class.new.available?(repository: fork_repo, job: job)

      expect(available).to be(false)
      expect(reason).to include("upstream_export is not enabled")
    end

    it "requires the repository to have an in-instance upstream_repository" do
      standalone_repo = Factories.repository(user: user)
      standalone_job = Factories.job_record(user: user, repository: standalone_repo, issue_number: 2, state: "approved", branch_name: "syrus/issue-2")

      available, reason = described_class.new.available?(repository: standalone_repo, job: standalone_job)

      expect(available).to be(false)
      expect(reason).to include("no in-instance upstream_repository")
    end

    it "is available once every guard passes" do
      configure_export

      available, reason = described_class.new.available?(repository: fork_repo, job: job)

      expect(available).to be(true)
      expect(reason).to be_nil
    end
  end

  describe "#dispatch! (via RefMovementAction.dispatch!)" do
    it "dispatches an upstream_export workflow and records source/target on the audit row" do
      configure_export(branch: "develop")

      record = RefMovementAction.dispatch!(repository: fork_repo, actor: user, action: "send_job_upstream", source: job)

      expect(record).to be_dispatched
      expect(record.job).to eq(job)
      expect(record.source_kind).to eq("job_branch")
      expect(record.source_ref).to eq("syrus/issue-1")
      expect(record.target_kind).to eq("upstream_intake")
      expect(record.target_ref).to eq("develop")
      expect(record.target_repository).to eq(canonical)
      expect(record.target_inferred).to be(true)
      expect(record.mode).to eq("manual_pr")
      expect(record.grade_phases).to eq([ "promotion" ])
      expect(record.workflow).to be_present
      expect(record.workflow.trigger_kind).to eq("upstream_export")
    end

    it "records a blocked row instead of raising when the job is not eligible" do
      configure_export
      job.update_columns(state: "closed", closure_reason: "pr_merged")

      record = RefMovementAction.dispatch!(repository: fork_repo, actor: user, action: "send_job_upstream", source: job)

      expect(record).to be_blocked
      expect(record.blocked_reason).to include("not open")
      expect(record.workflow).to be_nil
    end

    it "raises ArgumentError when source is not a Job" do
      configure_export

      expect {
        RefMovementAction.dispatch!(repository: fork_repo, actor: user, action: "send_job_upstream", source: "not-a-job")
      }.to raise_error(ArgumentError)
    end
  end
end
