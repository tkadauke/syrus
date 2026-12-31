require "rails_helper"

RSpec.describe UpstreamExportDispatcher do
  let_it_be(:user) { Factories.user }
  let_it_be(:canonical) { Factories.repository(user: user, default_branch: "main") }
  let_it_be(:fork_repo) { Factories.repository(user: user, default_branch: "main", upstream_repository: canonical) }
  let_it_be(:job) { Factories.job_record(user: user, repository: fork_repo, issue_number: 1, state: "approved", branch_name: "syrus/issue-1") }

  def configure_export(export_after_approval:, upstream_export_enabled: true)
    config = <<~YAML
      delivery:
        upstream_export:
          enabled: #{upstream_export_enabled}
          after_local_approval: #{export_after_approval}
    YAML
    allow(RepositoryBareClone).to receive(:new).and_call_original
    clone = RepositoryBareClone.new(fork_repo)
    allow(clone).to receive(:read_from_default_branch).and_call_original
    allow(clone).to receive(:read_from_default_branch).with(".syrus.yml").and_return(config)
    allow(RepositoryBareClone).to receive(:new).with(fork_repo).and_return(clone)
  end

  describe ".call!" do
    it "dispatches an upstream_export workflow onto the existing job when eligible" do
      configure_export(export_after_approval: true)

      described_class.call!(job)

      workflow = job.workflows.order(:id).last
      expect(workflow).to be_present
      expect(workflow.trigger_kind).to eq("upstream_export")
      expect(workflow.job).to eq(job)
      expect(workflow.runs).to include(have_attributes(state: "queued"))
    end

    it "does not create a synthetic anchor job — it dispatches onto the job passed in" do
      configure_export(export_after_approval: true)

      expect { described_class.call!(job) }.not_to change(Job, :count)
    end

    it "does not dispatch when upstream export is not configured to fire after local approval" do
      configure_export(export_after_approval: false)

      described_class.call!(job)

      expect(job.workflows.where(trigger_kind: "upstream_export")).to be_empty
    end

    it "does not dispatch when the job's repository has no in-instance upstream_repository" do
      standalone_repo = Factories.repository(user: user)
      standalone_job = Factories.job_record(user: user, repository: standalone_repo, issue_number: 2, state: "approved", branch_name: "syrus/issue-2")

      described_class.call!(standalone_job)

      expect(standalone_job.workflows).to be_empty
    end

    it "does not dispatch when the job is not open" do
      configure_export(export_after_approval: true)
      job.update_columns(state: "closed", closure_reason: "pr_merged")

      described_class.call!(job)

      expect(job.workflows.where(trigger_kind: "upstream_export")).to be_empty
    end

    it "does not dispatch when the job has no branch yet" do
      configure_export(export_after_approval: true)
      job.update_columns(branch_name: nil)

      described_class.call!(job)

      expect(job.workflows.where(trigger_kind: "upstream_export")).to be_empty
    end

    it "is idempotent once a JobPrLink already recorded a published PR number" do
      configure_export(export_after_approval: true)
      JobPrLink.record!(job: job, role: JobPrLink::ROLE_UPSTREAM_EXPORT, pr_number: 55)

      described_class.call!(job)

      expect(job.workflows.where(trigger_kind: "upstream_export")).to be_empty
    end

    it "does not dispatch a second workflow while one is already queued or running" do
      configure_export(export_after_approval: true)
      Workflow.create!(job: job, trigger_kind: "upstream_export", state: "queued")

      expect { described_class.call!(job) }.not_to change { job.workflows.count }
    end

    it "dispatches again once a prior upstream_export workflow has already finished without recording a PR link" do
      configure_export(export_after_approval: true)
      Workflow.create!(job: job, trigger_kind: "upstream_export", state: "failed", finished_at: Time.current)

      described_class.call!(job)

      expect(job.workflows.where(trigger_kind: "upstream_export").order(:id).last.runs).to include(have_attributes(state: "queued"))
    end

    describe "explicit: true (Story 11's send_job_upstream ref-movement action)" do
      it "dispatches even when after_local_approval is false, as long as upstream_export is enabled" do
        configure_export(export_after_approval: false, upstream_export_enabled: true)

        described_class.call!(job, explicit: true)

        workflow = job.workflows.order(:id).last
        expect(workflow).to be_present
        expect(workflow.trigger_kind).to eq("upstream_export")
      end

      it "still does not dispatch when upstream_export itself is disabled" do
        configure_export(export_after_approval: false, upstream_export_enabled: false)

        described_class.call!(job, explicit: true)

        expect(job.workflows.where(trigger_kind: "upstream_export")).to be_empty
      end

      it "does not affect the default (non-explicit) auto-trigger gate" do
        configure_export(export_after_approval: false, upstream_export_enabled: true)

        described_class.call!(job)

        expect(job.workflows.where(trigger_kind: "upstream_export")).to be_empty
      end
    end
  end
end
