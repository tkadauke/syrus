require "rails_helper"

RSpec.describe "Telegram linking model conformance" do
  fixture = FormalConformance.fixture("telegram_linking")

  it "passes Telegram's fixed platform and sender fields to the real consumer" do
    example = fixture.cases.fetch(0)
    result = PlatformIdentityLinking::Result.new(outcome: :linked)
    allow(Syrus::Host::PlatformIdentityLinking).to receive(:consume).and_return(result)
    client = instance_double(Telegram::Client, send_message: nil)
    job = Telegram::PollUpdatesJob.new
    allow(job).to receive(:telegram_client).and_return(client)

    job.send(:handle_linking, token: "signed-token", from: { "id" => 42, "username" => "alice" })

    expect(Syrus::Host::PlatformIdentityLinking).to have_received(:consume).with(
      token: "signed-token", platform: example.fetch("platform"), external_id: 42, external_handle: "alice"
    )
  end
end
