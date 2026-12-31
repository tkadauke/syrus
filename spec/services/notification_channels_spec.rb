require "rails_helper"

RSpec.describe NotificationChannels do
  include ActiveJob::TestHelper

  let(:user) { Factories.user }
  let(:delivered) { [] }

  before do
    @registered = PlatformDelivery::Registry.instance_variable_get(:@runtime_adapters)
    sink = delivered
    PlatformDelivery::Registry.register("slack", Class.new do
      define_method(:deliver) { |message:, platform_identity:| sink << [ platform_identity.external_id, message.extract_text_from_content ] }
    end)
  end

  after { PlatformDelivery::Registry.instance_variable_set(:@runtime_adapters, @registered) }

  def link_slack = PlatformIdentity.create!(user: user, platform: "slack", external_id: "U1", linked_at: Time.current)

  it "hands the text to a linked platform's adapter" do
    link_slack

    result = described_class.deliver(user: user, body: "Something broke", channels: %w[slack])

    expect(result).to eq(%w[slack])
    expect(delivered).to eq([ [ "U1", "Something broke" ] ])
  end

  it "withholds scoped messages from linked platforms when the target cannot be resolved" do
    link_slack
    notification = user.notifications.create!(kind: "job_failed", body: "Update")
    authorization = { notification_id: notification.id, scope: { "missing-target" => {} } }

    described_class.deliver(user: user, body: notification.body, channels: %w[slack], authorization: authorization)

    expect(delivered).to be_empty
  end

  it "skips a platform the user has not linked" do
    expect(described_class.deliver(user: user, body: "x", channels: %w[slack])).to eq([])
    expect(delivered).to be_empty
  end

  it "skips a channel that is not installed" do
    expect(described_class.deliver(user: user, body: "x", channels: %w[carrier_pigeon])).to eq([])
  end

  it "sends mail to the user's address in their language, with a link to the target" do
    user.update!(locale: "de")

    expect { described_class.deliver(user: user, body: "Something broke", channels: %w[mail], target_path: "/admin/monitors/incidents") }
      .to have_enqueued_mail(NotificationChannelMailer, :notice)

    mail = NotificationChannelMailer.with(locale: "de").notice(user, "Something broke", "/admin/monitors/incidents")
    expect(mail.to).to eq([ user.email_address ])
    expect(mail.subject).to eq("[Syrus] Something broke")
    expect(mail.text_part.body.to_s).to include("Something broke", "Syrus öffnen", "/admin/monitors/incidents")
  end

  it "names each channel once and keeps going when one raises" do
    link_slack
    allow(PlatformDelivery::Registry).to receive(:for).and_raise("down")

    expect(described_class.deliver(user: user, body: "x", channels: %w[slack mail slack])).to eq(%w[mail])
  end

  describe "through NotificationService.create_for" do
    before { allow(ActionCable.server).to receive(:broadcast) }

    it "creates the in-app notification and delivers it on the channels" do
      link_slack

      notification = NotificationService.create_for(user: user, kind: "monitor_incident_opened", body: "Down", target_path: "/admin/monitors/incidents", channels: %w[slack])

      expect(notification).to have_attributes(kind: "monitor_incident_opened", target_path: "/admin/monitors/incidents")
      expect(delivered).to eq([ [ "U1", "Down" ] ])
    end

    it "delivers on no channel without any" do
      link_slack

      NotificationService.create_for(user: user, kind: "monitor_teardown_failed", body: "Down")

      expect(delivered).to be_empty
    end

    it "delivers nothing when the user turned the kind off" do
      link_slack
      user.update!(notification_preferences: { "monitor_incident_opened" => false })

      expect(NotificationService.create_for(user: user, kind: "monitor_incident_opened", body: "Down", channels: %w[slack])).to be_nil
      expect(delivered).to be_empty
    end
  end
end
