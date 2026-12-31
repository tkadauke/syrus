require "rails_helper"

RSpec.describe RefMovementActions::PromoteDevelopmentToRelease do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, default_branch: "main") }
  include_context "delivery repositories"

  def configure_promotion(enabled: true)
    write_bare_clone(repository, syrus_yml: <<~YAML)
      delivery:
        tracks:
          default:
            branch: develop
        promotion:
          enabled: #{enabled}
          mode: manual_pr
    YAML
  end

  it "is unavailable when promotion is disabled" do
    configure_promotion(enabled: false)

    expect(described_class.new.available?(repository: repository)).to eq([ false, "promotion is not enabled" ])
  end

  it "defaults refs from DeliveryPolicy and creates the workflow and audit record" do
    configure_promotion
    record = RefMovementAction.dispatch!(repository: repository, actor: user, action: "promote_development_to_release")

    expect(record).to be_dispatched
    expect(record.source_ref).to eq("develop")
    expect(record.target_ref).to eq("main")
    expect(record.target_inferred).to be(true)
    expect(record.workflow.trigger_kind).to eq("promotion")
  end

  it "accepts explicit source and target overrides" do
    configure_promotion
    record = RefMovementAction.dispatch!(repository: repository, actor: user, action: "promote_development_to_release", source: "next", target: "release")

    expect(record.source_ref).to eq("next")
    expect(record.target_ref).to eq("release")
    expect(record.target_inferred).to be(false)
  end

  it "blocks a second dispatch and identifies the in-flight workflow" do
    configure_promotion
    first = RefMovementAction.dispatch!(repository: repository, actor: user, action: "promote_development_to_release")
    second = RefMovementAction.dispatch!(repository: repository, actor: user, action: "promote_development_to_release")

    expect(second).to be_blocked
    expect(second.blocked_reason).to eq("promotion workflow #{first.workflow_id} is already queued")
  end
end
