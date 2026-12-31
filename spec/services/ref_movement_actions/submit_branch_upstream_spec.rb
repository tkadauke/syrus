require "rails_helper"

RSpec.describe RefMovementActions::SubmitBranchUpstream do
  let_it_be(:user) { Factories.user }
  let_it_be(:canonical) { Factories.repository(user: user, default_branch: "main") }
  let_it_be(:fork_repo) { Factories.repository(user: user, default_branch: "main", upstream_repository: canonical) }
  include_context "delivery repositories"

  def configure_export(repository = fork_repo, enabled: true)
    write_bare_clone(repository, syrus_yml: <<~YAML)
      delivery:
        tracks:
          default:
            branch: develop
        upstream_export:
          enabled: #{enabled}
        ref_movement_actions:
          submit_branch_upstream:
            enabled: true
            source: { kind: branch }
            target: { kind: upstream_intake }
            mode: manual_pr
    YAML
  end

  describe "#available?" do
    it "requires the repository to have an in-instance upstream_repository" do
      standalone_repo = Factories.repository(user: user)

      available, reason = described_class.new.available?(repository: standalone_repo)

      expect(available).to be(false)
      expect(reason).to include("no in-instance upstream_repository")
    end

    it "requires upstream_export to be enabled" do
      configure_export(fork_repo, enabled: false)

      available, reason = described_class.new.available?(repository: fork_repo)

      expect(available).to be(false)
      expect(reason).to include("upstream_export is not enabled")
    end

    it "is available once every guard passes" do
      configure_export

      available, reason = described_class.new.available?(repository: fork_repo)

      expect(available).to be(true)
      expect(reason).to be_nil
    end

    it "is blocked while a matching export is already in flight" do
      configure_export
      pending_job = Job.create!(user: user, repository: fork_repo, kind: "direct", issue_number: nil, branch_name: "develop", issue_title: "x", issue_body: "x", priority: "high")
      Workflow.create!(job: pending_job, trigger_kind: "upstream_export", state: "queued")

      available, reason = described_class.new.available?(repository: fork_repo)

      expect(available).to be(false)
      expect(reason).to include("already in flight")
    end
  end

  describe "#dispatch! (via RefMovementAction.dispatch!)" do
    it "creates a synthetic anchor Job and dispatches an upstream_export workflow" do
      configure_export

      expect { RefMovementAction.dispatch!(repository: fork_repo, actor: user, action: "submit_branch_upstream") }
        .to change(Job, :count).by(1)

      record = RefMovementAction.last
      expect(record).to be_dispatched
      expect(record.source_kind).to eq("branch")
      expect(record.source_ref).to eq("develop")
      expect(record.target_kind).to eq("upstream_intake")
      expect(record.target_ref).to eq("main")
      expect(record.target_repository).to eq(canonical)
      expect(record.target_inferred).to be(true)
      expect(record.job.branch_name).to eq("develop")
      expect(record.job.issue_number).to be_nil
      expect(record.workflow.trigger_kind).to eq("upstream_export")
    end

    it "uses an explicit source_branch/target_branch override and marks target_inferred false" do
      configure_export

      record = RefMovementAction.dispatch!(
        repository: fork_repo, actor: user, action: "submit_branch_upstream",
        source: "feature/custom", target: "release/1.0"
      )

      expect(record).to be_dispatched
      expect(record.source_ref).to eq("feature/custom")
      expect(record.target_ref).to eq("release/1.0")
      expect(record.target_inferred).to be(false)
    end

    it "records a blocked row instead of raising when there is no upstream_repository" do
      standalone_repo = Factories.repository(user: user)
      configure_export(standalone_repo)

      record = RefMovementAction.dispatch!(repository: standalone_repo, actor: user, action: "submit_branch_upstream")

      expect(record).to be_blocked
      expect(record.blocked_reason).to include("no in-instance upstream_repository")
      expect(record.job).to be_nil
    end
  end
end
