require "rails_helper"
require_relative "../../support/monitor_definitions"

RSpec.describe Monitors::MonitorVersion, :monitors do
  let_it_be(:monitor) { Monitors::Monitor.create!(name: "health", target: create_target) }

  def build_version(**attributes)
    monitor.versions.build({ number: 1, definition: definition }.merge(attributes))
  end

  it "stores a definition and exposes its parts" do
    version = build_version(definition: definition(teardown: [ health_step("id" => "cleanup") ], modules: [ { "name" => "helpers", "version" => 1 } ])).tap(&:save!)

    expect(version.steps.map { |step| step["id"] }).to eq([ "health" ])
    expect(version.teardown_steps.map { |step| step["id"] }).to eq([ "cleanup" ])
    expect(version.module_references).to eq([ { "name" => "helpers", "version" => 1 } ])
    expect(version.approval_state).to eq("not_required")
  end

  it "needs a positive number that is unique per monitor" do
    build_version.save!

    expect(build_version).not_to be_valid
    expect(build_version(number: 0)).not_to be_valid
    expect(build_version(number: 2)).to be_valid
  end

  it "needs an object as its definition" do
    expect(build_version(definition: [])).not_to be_valid
  end

  describe "approval state" do
    it "is not required for a change that does not loosen a check" do
      expect(build_version(loosening: false, approval_state: "not_required")).to be_valid
      expect(build_version(loosening: false, approval_state: "pending")).not_to be_valid
    end

    it "is never not_required for a loosening change" do
      version = build_version(loosening: true, approval_state: "not_required")

      expect(version).not_to be_valid
      expect(version.errors.of_kind?(:approval_state, :loosening_needs_approval)).to be(true)
      expect(build_version(loosening: true, approval_state: "pending")).to be_valid
    end

    it "refuses an unknown state" do
      expect(build_version(approval_state: "maybe")).not_to be_valid
    end

    it "moves once from pending to approved or rejected" do
      version = build_version(loosening: true, approval_state: "pending").tap(&:save!)
      expect(version).to be_pending

      version.update!(approval_state: "approved", decided_at: Time.current)
      expect(version).to be_usable_as_current

      version.approval_state = "rejected"
      expect(version).not_to be_valid
      expect(version.errors.of_kind?(:approval_state, :decision_not_allowed)).to be(true)
    end

    it "cannot move from not_required or be un-decided" do
      plain = build_version.tap(&:save!)
      plain.approval_state = "approved"
      expect(plain).not_to be_valid

      rejected = build_version(number: 2, loosening: true, approval_state: "pending").tap(&:save!)
      rejected.update!(approval_state: "rejected")
      expect(rejected).to be_rejected
      expect(rejected).not_to be_usable_as_current
      rejected.approval_state = "pending"
      expect(rejected).not_to be_valid
    end
  end

  describe "immutability" do
    let!(:version) { build_version.tap(&:save!) }

    %w[number definition loosening changes_summary].each do |attribute|
      it "refuses to change #{attribute}" do
        version[attribute] = { "number" => 9, "definition" => { "steps" => [] }, "loosening" => true, "changes_summary" => [ { "kind" => "x" } ] }.fetch(attribute)

        expect(version).not_to be_valid
        expect(version.errors.of_kind?(:base, :immutable)).to be(true)
      end
    end

    it "refuses to be destroyed" do
      expect(version.destroy).to be(false)
      expect(described_class.exists?(version.id)).to be(true)
    end
  end

  it "knows whether it is the monitor's current version" do
    version = build_version.tap(&:save!)
    expect(version).not_to be_current

    monitor.update!(current_version: version)
    expect(version.reload).to be_current
  end
end
