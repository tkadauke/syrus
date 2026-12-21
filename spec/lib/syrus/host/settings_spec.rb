require "rails_helper"

RSpec.describe Syrus::Host::Settings do
  describe ".coworker_environment_automatic_rollback_threshold" do
    it "uses the legacy setting until the environment policy explicitly owns the threshold" do
      setting = AppSetting.current
      setting.update!(
        coworker_environment_launch_failure_threshold: 5,
        coworker_environment_policy: {}
      )

      expect(described_class.coworker_environment_automatic_rollback_threshold).to eq(5)

      setting.update!(coworker_environment_policy: CoworkerEnvironmentPolicy.current.deep_merge(
        "base" => { "automatic_rollback_threshold" => 2 }
      ))

      expect(described_class.coworker_environment_automatic_rollback_threshold).to eq(2)
    end
  end

  it "exposes the rollback retention count without exposing setting storage" do
    AppSetting.current.update!(coworker_environment_rollback_retention_count: 4)

    expect(described_class.coworker_environment_rollback_retention_count).to eq(4)
  end
end
