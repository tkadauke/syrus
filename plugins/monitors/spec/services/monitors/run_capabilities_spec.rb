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
    expect(described_class.required_for(version_for(health_step, browser_step))).to eq("runtime" => [ "browser" ])
  end

  it "ignores a permanently disabled browser step, and counts temporary disables before and after expiry" do
    disabled = browser_step("enabled" => false, "disabled_reason" => "flaky")
    temporary = browser_step("enabled" => false, "disabled_reason" => "flaky", "disabled_until" => 1.day.from_now.iso8601)
    expired = browser_step("enabled" => false, "disabled_reason" => "flaky", "disabled_until" => 1.day.ago.iso8601)

    expect(described_class.required_for(version_for(health_step, disabled))).to eq({})
    expect(described_class.required_for(version_for(health_step, temporary))).to eq("runtime" => [ "browser" ])
    expect(described_class.required_for(version_for(health_step, expired))).to eq("runtime" => [ "browser" ])
  end

  it "needs the browser capability for a poll that repeats a browser step" do
    poll = { "id" => "wait", "type" => "poll", "config" => { "step" => { "type" => "browser", "config" => { "actions" => [] } }, "interval_ms" => 1_000, "deadline_ms" => 5_000 }, "assertions" => [] }

    expect(described_class.required_for(version_for(poll))).to eq("runtime" => [ "browser" ])
  end

  it "needs nothing for a poll that repeats an http step" do
    poll = { "id" => "wait", "type" => "poll", "config" => { "step" => { "type" => "http", "config" => { "method" => "GET", "path" => "/" } } }, "assertions" => [] }

    expect(described_class.required_for(version_for(poll))).to eq({})
  end

  it "counts a browser step in teardown" do
    expect(described_class.required_for(version_for(health_step, teardown: [ browser_step ]))).to eq("runtime" => [ "browser" ])
  end

  describe ".satisfied?" do
    it "is satisfied when the worker offers every needed token" do
      expect(described_class.satisfied?({ "runtime" => [ "browser" ] }, { "runtime" => %w[docker browser], "os" => [ "linux" ] })).to be(true)
    end

    it "is not satisfied without the token, or with an unknown dimension" do
      expect(described_class.satisfied?({ "runtime" => [ "browser" ] }, { "runtime" => [ "docker" ] })).to be(false)
      expect(described_class.satisfied?({ "runtime" => [ "browser" ] }, nil)).to be(false)
      expect(described_class.satisfied?({}, nil)).to be(true)
    end

    it "reads symbol-keyed worker capabilities" do
      expect(described_class.satisfied?({ "runtime" => [ "browser" ] }, { runtime: [ "browser" ] })).to be(true)
    end
  end

  it "lists the live workers that can run a need" do
    register_worker("plain")
    register_worker("browsery", capabilities: { "runtime" => [ "browser" ] })
    InstanceVersion.where(hostname: "browsery").update_all(role: "web")
    register_worker("browser-worker", capabilities: { "runtime" => [ "browser" ] })

    expect(described_class.capable_hostnames({ "runtime" => [ "browser" ] })).to eq([ "browser-worker" ])
    expect(described_class.capable_hostnames({})).to contain_exactly("plain", "browser-worker")
  end
end
