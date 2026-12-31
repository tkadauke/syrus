require "rails_helper"

RSpec.describe RefMovementActionsSummary do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  def configure_export(enabled: true)
    allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).and_call_original
    allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).with(".syrus.yml").and_return(<<~YAML)
      delivery:
        upstream_export:
          enabled: true
        ref_movement_actions:
          send_job_upstream:
            enabled: #{enabled}
            mode: manual_pr
            source: { kind: job_branch }
            target: { kind: upstream_intake }
    YAML
  end

  let_it_be(:job) do
    repository.update!(upstream_repository: Factories.repository(user: user))
    Factories.job_record(repository: repository, state: "approved", branch_name: "feature")
  end

  it "returns an empty array when the repository has no ref_movement_actions configured" do
    expect(described_class.for(repository: repository)).to eq([])
  end

  it "reports an enabled, available action" do
    configure_export

    expect(described_class.for(repository: repository, job: job)).to include(
      a_hash_including(name: "send_job_upstream", enabled: true, mode: "manual_pr", available: true, blocked_reason: nil)
    )
  end

  it "reports a blocked reason for an enabled but unavailable action" do
    configure_export

    expect(described_class.for(repository: repository)).to include(
      a_hash_including(name: "send_job_upstream", available: false, blocked_reason: a_string_including("job"))
    )
  end

  it "reports a disabled action as unavailable even for an eligible job" do
    configure_export(enabled: false)

    expect(described_class.for(repository: repository, job: job)).to include(
      a_hash_including(name: "send_job_upstream", enabled: false, available: false, blocked_reason: a_string_including("delivery.ref_movement_actions"))
    )
  end
end
