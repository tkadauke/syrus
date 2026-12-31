require "rails_helper"

RSpec.describe MobileDevices::PushDelivery do
  let_it_be(:user) { Factories.user }
  let(:notification) { NotificationService.create_for(user: user, kind: "job_failed", body: "Job failed", target_path: "/jobs/1") }
  let(:requests) { [] }
  let(:responses) { {} }
  let(:configuration) do
    Apns::Configuration.new(team_id: "TEAM123456", key_id: "KEY1234567",
      private_key_pem: OpenSSL::PKey::EC.generate("prime256v1").to_pem, default_topic: "dev.syrus.app")
  end
  let(:client) do
    transport = lambda do |url:, headers:, body:|
      token = url.split("/").last
      requests << { token:, collapse_id: headers["apns-collapse-id"], payload: JSON.parse(body, symbolize_names: true) }
      response = responses.fetch(token, [ 200, "", nil ])
      raise response if response.is_a?(Exception)

      response
    end
    Apns::Client.new(configuration:, transport:)
  end

  def register(token)
    MobileDevice.register!(user: user, session: nil, attributes: { token: token, bundle_id: "dev.syrus.app" })
  end

  it "sends to active devices, disables dead tokens and keeps others" do
    good = register("aa" * 32)
    dead = register("bb" * 32)
    responses[dead.token] = [ 410, { reason: "Unregistered" }.to_json, nil ]

    expect(described_class.new(notification, client: client).call).to eq(1)
    expect(dead.reload.disabled_at).to be_present
    expect(good.reload.last_delivered_at).to be_present
    expect(requests.pluck(:token)).to contain_exactly(good.token, dead.token)
    expect(requests).to all(include(payload: hash_including(aps: hash_including(badge: 1, alert: hash_including(body: "Job failed")), syrus: hash_including(target_path: "/jobs/1", kind: "job_failed"))))
  end

  it "groups and collapses alerts by Job, chat, or repository" do
    device = register("dd" * 32)
    device.update!(server_identifier: "ab" * 32)

    job = Factories.job_record(user: user)
    grouped = Notification.create!(user: user, job: job, kind: "job_failed", body: "Failed", target_path: "/jobs/#{job.id}")
    described_class.new(grouped, client: client).call

    expect(requests.sole).to match(hash_including(
      collapse_id: "job-#{job.id}",
      payload: hash_including(
        aps: hash_including("thread-id": "job-#{job.id}"),
        syrus: hash_including(server_id: "ab" * 32, grouping_identifier: "job-#{job.id}")
      )
    ))
    expect(Notification.new(target_path: "/chats/42#message-7").mobile_grouping_identifier).to eq("chat-42")
    expect(Notification.new(repository_id: 9).mobile_grouping_identifier).to eq("repository-9")
  end

  it "does nothing when APNs is not configured" do
    register("aa" * 32)
    allow(configuration).to receive(:configured?).and_return(false)
    expect(described_class.new(notification, client: client).call).to eq(0)
    expect(requests).to be_empty
  end

  it "binds an eligible action contract to a registered server" do
    job = Factories.job_record(user: user, state: "implemented", pr_number: 9)
    actionable = Notification.create!(user: user, job: job, kind: "job_implemented", body: "Ready", target_path: "/jobs/#{job.id}")
    device = register("cc" * 32)
    device.update!(server_identifier: "ab" * 32)

    described_class.new(actionable, client: client).call

    expect(requests.sole).to match(hash_including(payload: hash_including(
      aps: hash_including(category: "SYRUS_ACTIONS_V1_OPEN_JOB_VIEW_PR_APPROVE"),
      syrus: hash_including(
        server_id: "ab" * 32,
        action_contract: hash_including(version: 1, actions: include(hash_including(id: "approve")))
      )
    )))
  end

  it "survives transport errors on one device" do
    device = register("aa" * 32)
    responses[device.token] = Errno::ECONNRESET.new
    expect(described_class.new(notification, client: client).call).to eq(0)
    expect(requests).not_to be_empty
  end

  it "is enqueued by NotificationService only for users with active devices" do
    expect { NotificationService.create_for(user: user, kind: "job_failed", body: "x") }.not_to have_enqueued_job(MobilePushDeliveryJob)
    register("aa" * 32)
    expect { NotificationService.create_for(user: user, kind: "job_implemented", body: "y") }.to have_enqueued_job(MobilePushDeliveryJob)
  end
end
