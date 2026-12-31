require "rails_helper"

RSpec.describe PromotionDispatcher do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, default_branch: "main") }

  before do
    allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).and_call_original
    allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).with(".syrus.yml").and_return(<<~YAML)
      delivery:
        tracks:
          default:
            branch: develop
    YAML
  end

  it "creates a synthetic direct anchor Job with no GitHub issue" do
    job = described_class.call!(repository: repository).job
    expect(job.kind).to eq("direct")
    expect(job.issue_number).to be_nil
    expect(job.repository).to eq(repository)
    expect(job.user).to eq(user)
    expect(job.issue_title).to eq("Promote develop into main")
  end

  it "dispatches a Workflows::Promotion workflow seeded with the resolved refs" do
    workflow = described_class.call!(repository: repository)

    expect(workflow.trigger_kind).to eq("promotion")
    expect(workflow.artifact("promotion_source_branch")).to eq("develop")
    expect(workflow.artifact("promotion_target_branch")).to eq("main")
  end

  it "queues the first promotion run" do
    workflow = described_class.call!(repository: repository)

    expect(workflow.first_step.runs.sole).to be_queued
  end

  it "honors explicit source_branch/target_branch overrides instead of resolving from DeliveryPolicy" do
    workflow = described_class.call!(repository: repository, source_branch: "release/1.0", target_branch: "main")

    expect(workflow.artifact("promotion_source_branch")).to eq("release/1.0")
  end

  it "defaults the anchor Job's user to the repository owner when no user is given" do
    workflow = described_class.call!(repository: repository)

    expect(workflow.job.user).to eq(repository.user)
  end
end
