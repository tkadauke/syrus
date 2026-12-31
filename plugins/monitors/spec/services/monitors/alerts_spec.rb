require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::Alerts, :monitors do
  include ActiveJob::TestHelper

  # Stands in for the Telegram and Discord platform adapters, which are plugins.
  let(:delivered) { Hash.new { |hash, key| hash[key] = [] } }
  let(:adapter_for) do
    sink = delivered
    lambda do |platform|
      Class.new do
        define_method(:deliver) { |message:, platform_identity:| sink[platform] << [ platform_identity.external_id, message.extract_text_from_content ] }
      end
    end
  end
  let_it_be(:admin) { Factories.user(admin: true) }
  let(:monitor) { create_monitor_with_version(name: "checkout") }

  before do
    allow(PlatformDelivery::Registry).to receive(:for).and_call_original
    allow(PlatformDelivery::Registry).to receive(:registered?).and_call_original
    allow(PlatformIdentity).to receive(:available_platforms).and_wrap_original { |original| original.call | %w[telegram discord] }
    %w[telegram discord].each do |platform|
      allow(PlatformDelivery::Registry).to receive(:registered?).with(platform).and_return(true)
      allow(PlatformDelivery::Registry).to receive(:for).with(platform).and_return(adapter_for.call(platform).new)
      Factories.platform_identity(user: admin, platform: platform, external_id: "#{platform}-1")
    end
    monitor.update!(notification_channels: %w[telegram discord mail], alert_policy: "alert_only")
  end

  def notifications(kind) = Notification.where(kind: kind)
  def mails = enqueued_jobs.select { |job| job["job_class"] == "ActionMailer::MailDeliveryJob" }

  describe "a confirmed failure that opens" do
    it "sends exactly one notification on each channel of the alert policy" do
      confirm_failure(monitor)

      expect(notifications("monitor_incident_opened").count).to eq(1)
      expect(delivered["telegram"].size).to eq(1)
      expect(delivered["discord"].size).to eq(1)
      expect(mails.size).to eq(1)
      expect(delivered["telegram"].first.last).to eq("Monitor checkout has a confirmed failure at step health: assertion failed.")
      expect(notifications("monitor_incident_opened").sole.target_path).to eq("/monitors/failures")
    end

    it "uses only the channels the alert policy chose" do
      monitor.update!(notification_channels: %w[discord])

      confirm_failure(monitor)

      expect(delivered["discord"].size).to eq(1)
      expect(delivered["telegram"]).to be_empty
      expect(mails).to be_empty
      expect(notifications("monitor_incident_opened").count).to eq(1)
    end

    it "does not send again when another confirmation extends the open failure" do
      confirm_failure(monitor)
      confirm_failure(monitor)

      expect(Monitors::Failure.sole.failure_count).to eq(2)
      expect(notifications("monitor_incident_opened").count).to eq(1)
      expect(delivered["telegram"].size).to eq(1)
      expect(mails.size).to eq(1)
    end

    it "does not send twice for one failure however often it is asked to" do
      confirm_failure(monitor)
      incident = Monitors::Failure.sole

      2.times { described_class.incident_opened(incident) }

      expect(notifications("monitor_incident_opened").count).to eq(1)
      expect(delivered["discord"].size).to eq(1)
    end

    it "alerts again for a new failure after the earlier one closed" do
      confirm_failure(monitor)
      2.times { finish_run(monitor, "passed") }
      confirm_failure(monitor)

      expect(Monitors::Failure.count).to eq(2)
      expect(notifications("monitor_incident_opened").count).to eq(2)
      expect(delivered["telegram"].size).to eq(2)
    end

    it "still opens the failure when sending fails" do
      allow(Syrus::Host::NotificationService).to receive(:create_for).and_raise("boom")

      confirm_failure(monitor)

      expect(Monitors::Failure.sole).to be_open
    end

    it "keeps trying the other channels when one fails" do
      allow(PlatformDelivery::Registry).to receive(:for).with("telegram").and_raise("down")

      confirm_failure(monitor)

      expect(delivered["discord"].size).to eq(1)
      expect(mails.size).to eq(1)
    end
  end

  describe "no alert" do
    it "is sent for a flake" do
      finish_repeat(finish_run(monitor, "assertion_failed"), "passed")

      expect(Monitors::Failure.count).to eq(0)
      expect(Notification.count).to eq(0)
      expect(delivered).to be_empty
      expect(mails).to be_empty
    end

    it "is sent while the repeats are still outstanding" do
      root = finish_run(monitor, "assertion_failed")
      finish_repeat(root, "assertion_failed")

      expect(Notification.count).to eq(0)
      expect(delivered).to be_empty
    end

    it "is sent for a dry run or an interrupted run" do
      run = create_run(monitor, state: "running")
      run.step_results.create!(step_id: "health", position: 0, duration_ms: 1, outcome: "assertion_failed", fields: MonitorRuns::FAILING_FIELDS.fetch("assertion_failed"))
      run.record_interruption!

      expect(Notification.count).to eq(0)
      expect(delivered).to be_empty
    end
  end

  describe "a teardown failure" do
    def finish_with_teardown(outcome: "passed")
      run = create_run(monitor)
      run.begin_execution!
      run.step_results.create!(step_id: "health", position: 0, duration_ms: 1, outcome: "passed", fields: {})
      run.step_results.create!(step_id: "cleanup", position: 0, phase: "teardown", duration_ms: 1, outcome: outcome, fields: MonitorRuns::FAILING_FIELDS.fetch(outcome, {}))
      run.record_pass!
      run.reload
    end

    it "sends exactly one notification on each channel, and leaves the run passed" do
      run = finish_with_teardown(outcome: "script_error")

      expect(run.state).to eq("passed")
      expect(Monitors::Failure.count).to eq(0)
      expect(notifications("monitor_teardown_failed").count).to eq(1)
      expect(notifications("monitor_teardown_failed").sole.target_path).to eq("/monitors/runs/#{run.id}")
      expect(delivered["telegram"].size).to eq(1)
      expect(delivered["discord"].size).to eq(1)
      expect(mails.size).to eq(1)
      expect(notifications("monitor_incident_opened")).to be_empty
    end

    it "keeps teardown alerts enabled when the saved opening alert preference is off" do
      admin.update!(notification_preferences: { "monitor_incident_opened" => false })
      confirm_failure(monitor)
      finish_with_teardown(outcome: "script_error")

      expect(Notification.pluck(:kind)).to eq([ "monitor_teardown_failed" ])
      expect(delivered["telegram"].size).to eq(1)
    end

    it "sends nothing when every teardown step passed" do
      finish_with_teardown(outcome: "passed")

      expect(Notification.count).to eq(0)
    end

    it "does not send twice for one run" do
      run = finish_with_teardown(outcome: "script_error")

      2.times { described_class.teardown_failed(run) }

      expect(notifications("monitor_teardown_failed").count).to eq(1)
    end
  end

  it "notifies each administrator and no one else" do
    other = Factories.user(admin: true)
    Factories.user(admin: false)

    confirm_failure(monitor)

    expect(notifications("monitor_incident_opened").pluck(:user_id)).to contain_exactly(admin.id, other.id)
  end

  it "respects an administrator who turned the kind off" do
    admin.update!(notification_preferences: { "monitor_incident_opened" => false })

    confirm_failure(monitor)

    expect(notifications("monitor_incident_opened")).to be_empty
    expect(delivered).to be_empty
  end
end
