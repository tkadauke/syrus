require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::RunCapabilities, :monitors do
  def browser_step(**extra)
    { "id" => "shot", "type" => "browser", "config" => { "actions" => {}, "timeout_ms" => 60_000 }, "assertions" => [] }.merge(extra)
  end

  def version_for(*steps, teardown: [])
    create_monitor_with_version(definition: definition(*steps, teardown: teardown)).current_version
  end

  it "needs nothing for steps without special needs" do
    expect(described_class.required_for(version_for(health_step))).to eq({})
  end

  it "needs the browser capability once a browser step exists" do
    expect(described_class.required_for(version_for(health_step, browser_step))).to eq("feature" => [ "browser" ])
  end

  it "ignores a disabled browser step, and counts one whose disable expired" do
    disabled = browser_step("enabled" => false, "disabled_reason" => "flaky")
    expired = browser_step("enabled" => false, "disabled_reason" => "flaky", "disabled_until" => 1.day.ago.iso8601)

    expect(described_class.required_for(version_for(health_step, disabled))).to eq({})
    expect(described_class.required_for(version_for(health_step, expired))).to eq("feature" => [ "browser" ])
  end

  it "counts a browser step in teardown" do
    expect(described_class.required_for(version_for(health_step, teardown: [ browser_step ]))).to eq("feature" => [ "browser" ])
  end

  describe ".satisfied?" do
    it "is satisfied when the worker offers every needed token" do
      expect(described_class.satisfied?({ "feature" => [ "browser" ] }, { "feature" => %w[docker browser], "os" => [ "linux" ] })).to be(true)
    end

    it "is not satisfied without the token, or with an unknown dimension" do
      expect(described_class.satisfied?({ "feature" => [ "browser" ] }, { "feature" => [ "docker" ] })).to be(false)
      expect(described_class.satisfied?({ "feature" => [ "browser" ] }, nil)).to be(false)
      expect(described_class.satisfied?({}, nil)).to be(true)
    end

    it "reads symbol-keyed worker capabilities" do
      expect(described_class.satisfied?({ "feature" => [ "browser" ] }, { feature: [ "browser" ] })).to be(true)
    end
  end

  it "lists the live workers that can run a need" do
    register_worker("plain")
    register_worker("browsery", capabilities: { "feature" => [ "browser" ] })
    InstanceVersion.where(hostname: "browsery").update_all(role: "web")
    register_worker("browser-worker", capabilities: { "feature" => [ "browser" ] })

    expect(described_class.capable_hostnames({ "feature" => [ "browser" ] })).to eq([ "browser-worker" ])
    expect(described_class.capable_hostnames({})).to contain_exactly("plain", "browser-worker")
  end
end
