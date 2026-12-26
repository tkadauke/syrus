require "rails_helper"
require_relative "../../support/monitor_definitions"

RSpec.describe Monitors::Monitor, :monitors do
  let(:target) { create_target }

  def build_monitor(**attributes) = described_class.new({ name: "health", target: target }.merge(attributes))

  def create_version(monitor, approval_state: "not_required", loosening: false)
    monitor.versions.create!(number: (monitor.versions.maximum(:number) || 0) + 1, definition: definition, approval_state: approval_state, loosening: loosening)
  end

  it "has sensible defaults" do
    monitor = build_monitor

    expect(monitor).to be_valid
    expect(monitor.interval_minutes).to eq(5)
    expect(monitor.alert_policy).to eq("investigate")
    expect(monitor.product_regression_handling).to eq("offer_fix")
    expect(monitor.after_deploy).to be(false)
    expect(monitor.notification_channels).to eq([])
    expect(monitor.enabled?).to be(true)
  end

  it "requires a unique name" do
    build_monitor.save!

    expect(build_monitor).not_to be_valid
    expect(build_monitor(name: "")).not_to be_valid
  end

  it "limits the interval to 1 to 1440 minutes" do
    [ 0, 1_441, -3 ].each { |minutes| expect(build_monitor(interval_minutes: minutes)).not_to be_valid }
    [ 1, 30, 60, 120, 1_440 ].each { |minutes| expect(build_monitor(interval_minutes: minutes)).to be_valid }
    expect(build_monitor(interval_minutes: 1.5)).not_to be_valid
  end

  it "accepts only the known alert policies and product regression handling" do
    expect(build_monitor(alert_policy: "alert_only")).to be_valid
    expect(build_monitor(alert_policy: "page_everyone")).not_to be_valid
    expect(build_monitor(product_regression_handling: "file_automatically")).to be_valid
    expect(build_monitor(product_regression_handling: "ignore")).not_to be_valid
  end

  it "accepts a list of distinct channel names" do
    expect(build_monitor(notification_channels: %w[telegram mail])).to be_valid
    expect(build_monitor(notification_channels: %w[telegram telegram])).not_to be_valid
    expect(build_monitor(notification_channels: [ "Not A Channel" ])).not_to be_valid
    expect(build_monitor(notification_channels: "telegram")).not_to be_valid
  end

  describe "disabling" do
    it "needs a reason" do
      monitor = build_monitor(enabled: false)

      expect(monitor).not_to be_valid
      expect(monitor.errors.of_kind?(:disabled_reason, :blank)).to be(true)
      expect(build_monitor(enabled: false, disabled_reason: "maintenance")).to be_valid
    end

    it "needs an expiry in the future when one is given" do
      expect(build_monitor(enabled: false, disabled_reason: "x", disabled_until: 1.hour.ago)).not_to be_valid
      expect(build_monitor(enabled: false, disabled_reason: "x", disabled_until: 1.hour.from_now)).to be_valid
    end

    it "reads as enabled once the expiry has passed, without a write" do
      monitor = build_monitor(enabled: false, disabled_reason: "maintenance", disabled_until: 1.hour.from_now)
      monitor.save!

      expect(monitor.enabled?).to be(false)
      expect(monitor.enabled(2.hours.from_now)).to be(true)
      expect(monitor.disable_expired?(2.hours.from_now)).to be(true)
      expect(monitor.disable_expired?(30.minutes.from_now)).to be(false)
      expect(monitor.reload.attributes["enabled"]).to be(false)
    end

    it "stays disabled with no expiry" do
      monitor = build_monitor(enabled: false, disabled_reason: "retired")
      monitor.save!

      expect(monitor.enabled(10.years.from_now)).to be(false)
    end

    it "turns every expired disable back on and leaves the others" do
      expired = build_monitor(name: "expired", enabled: false, disabled_reason: "x", disabled_until: 1.hour.from_now).tap(&:save!)
      pending = build_monitor(name: "pending", enabled: false, disabled_reason: "x", disabled_until: 3.days.from_now).tap(&:save!)
      forever = build_monitor(name: "forever", enabled: false, disabled_reason: "x").tap(&:save!)

      expect(described_class.reenable_expired!(2.hours.from_now)).to eq(1)

      expect(expired.reload.attributes.values_at("enabled", "disabled_reason", "disabled_until")).to eq([ true, nil, nil ])
      expect(pending.reload.attributes["enabled"]).to be(false)
      expect(forever.reload.attributes["enabled"]).to be(false)
    end
  end

  describe "current version" do
    it "may be an approved or not-required version of the same monitor" do
      monitor = build_monitor.tap(&:save!)
      version = create_version(monitor)

      monitor.current_version = version

      expect(monitor).to be_valid
      expect(monitor.definition).to eq(version.definition)
    end

    it "can never be a version that is pending or rejected" do
      monitor = build_monitor.tap(&:save!)

      %w[pending rejected].each do |state|
        monitor.current_version = create_version(monitor, approval_state: state, loosening: true)

        expect(monitor).not_to be_valid
        expect(monitor.errors.of_kind?(:current_version, :not_approved)).to be(true)
      end
    end

    it "can be an approved loosening version" do
      monitor = build_monitor.tap(&:save!)
      monitor.current_version = create_version(monitor, approval_state: "approved", loosening: true)

      expect(monitor).to be_valid
    end

    it "can never be another monitor's version" do
      monitor = build_monitor.tap(&:save!)
      other = build_monitor(name: "other").tap(&:save!)
      monitor.current_version = create_version(other)

      expect(monitor).not_to be_valid
      expect(monitor.errors.of_kind?(:current_version, :other_monitor)).to be(true)
    end
  end
end
