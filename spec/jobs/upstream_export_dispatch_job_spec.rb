require "rails_helper"

RSpec.describe UpstreamExportDispatchJob do
  let_it_be(:user) { Factories.user }
  it "dispatches an upstream export for the approved job" do
    canonical = Factories.repository(user: user)
    repository = Factories.repository(user: user, upstream_repository: canonical)
    job = Factories.job_record(user: user, repository: repository, state: "approved", branch_name: "syrus/issue-1")
    allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).and_call_original
    allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).with(".syrus.yml")
      .and_return("delivery:\n  upstream_export:\n    enabled: true\n")

    described_class.perform_now(job.id)

    expect(job.workflows.where(trigger_kind: "upstream_export").sole.first_step.runs).to exist
  end

  it "is a no-op when the job no longer exists" do
    expect { described_class.perform_now(-1) }.not_to change(Workflow, :count)
  end
end
