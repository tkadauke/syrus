require "rails_helper"

RSpec.describe MobileDevices::PushDelivery do
  let(:user) { Factories.user }
  let(:notification) { NotificationService.create_for(user: user, kind: "job_failed", body: "Job failed", target_path: "/jobs/1") }
  let(:client) { instance_double(Apns::Client, configured?: true) }

  def register(token)
    MobileDevice.register!(user: user, session: nil, attributes: { token: token, bundle_id: "dev.syrus.app" })
  end

  it "sends to active devices, disables dead tokens and keeps others" do
    good = register("aa" * 32)
    dead = register("bb" * 32)
    allow(client).to receive(:deliver) do |device:, **|
      device == dead ? Apns::Client::Result.new(status: 410, reason: "Unregistered") : Apns::Client::Result.new(status: 200)
    end

    expect(described_class.new(notification, client: client).call).to eq(1)
    expect(dead.reload.disabled_at).to be_present
    expect(good.reload.last_delivered_at).to be_present
    expect(client).to have_received(:deliver).twice.with(hash_including(payload: hash_including(aps: hash_including(badge: 1, alert: hash_including(body: "Job failed")), syrus: hash_including(target_path: "/jobs/1", kind: "job_failed"))))
  end

  it "does nothing when APNs is not configured" do
    register("aa" * 32)
    allow(client).to receive(:configured?).and_return(false)
    expect(client).not_to receive(:deliver)
    expect(described_class.new(notification, client: client).call).to eq(0)
  end

  it "survives transport errors on one device" do
    register("aa" * 32)
    allow(client).to receive(:deliver).and_raise(Errno::ECONNRESET)
    expect(described_class.new(notification, client: client).call).to eq(0)
  end

  it "derives a versioned action contract from the Job UI eligibility predicates" do
    job = Factories.job_record(user: user, state: "implemented", pr_number: 17)
    notification = NotificationService.create_for(
      user: user, kind: "job_implemented", job: job,
      pr_url: "https://github.com/acme/widgets/pull/17", body: "Ready"
    )
    allow(App::JobRetryActions).to receive(:for).with(job).and_return(
      implementation: { path: "/api/v1/app/jobs/#{job.id}/retry_implementation" }, failed_step: nil
    )

    payload = described_class.new(notification, client: client).payload_for(1)
    contract = payload.dig(:syrus, :action_contract)

    expect(contract).to include(version: 1, server_origin: "http://example.com")
    expect(contract[:category]).to eq("SYRUS_ACTIONS_V1_OPEN_JOB_VIEW_PR_APPROVE_RETRY")
    expect(contract[:actions].map { |action| action[:id] }).to eq(%w[open_job view_pr approve retry])
    expect(contract[:actions].last).to eq(id: "retry", kind: "confirmation", entity: "job", entity_id: job.id.to_s)
    expect(payload.dig(:aps, :category)).to eq(contract[:category])
  end

  it "does not advertise stale consequential actions" do
    job = Factories.job_record(user: user, state: "approved", pr_number: 17)
    notification = NotificationService.create_for(user: user, kind: "pr_merged", job: job, body: "Done")
    allow(App::JobRetryActions).to receive(:for).with(job).and_return(implementation: nil, failed_step: nil)

    contract = described_class.new(notification, client: client).payload_for(1).dig(:syrus, :action_contract)

    expect(contract[:actions].map { |action| action[:id] }).to eq([ "open_job" ])
    expect(contract[:category]).to eq("SYRUS_ACTIONS_V1_OPEN_JOB")
  end

  it "does not advertise actions for a Job the notification recipient cannot view" do
    owner = Factories.user
    job = Factories.job_record(user: owner, repository: Factories.repository(user: owner), state: "implemented")
    notification = Notification.create!(user: user, job: job, kind: "job_implemented", body: "Ready")

    payload = described_class.new(notification, client: client).payload_for(1)

    expect(payload.dig(:syrus, :action_contract)).to be_nil
    expect(payload.dig(:aps, :category)).to be_nil
  end

  it "is enqueued by NotificationService only for users with active devices" do
    expect { NotificationService.create_for(user: user, kind: "job_failed", body: "x") }.not_to have_enqueued_job(MobilePushDeliveryJob)
    register("aa" * 32)
    expect { NotificationService.create_for(user: user, kind: "job_implemented", body: "y") }.to have_enqueued_job(MobilePushDeliveryJob)
  end
end
