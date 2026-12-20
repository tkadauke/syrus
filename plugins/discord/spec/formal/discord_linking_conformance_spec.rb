require "rails_helper"

RSpec.describe "Discord linking model conformance" do
  fixture = FormalConformance.fixture("discord_linking")

  it "passes Discord's fixed platform and author fields to the real consumer" do
    example = fixture.cases.fetch(0)
    result = PlatformIdentityLinking::Result.new(outcome: :linked)
    allow(Syrus::Host::PlatformIdentityLinking).to receive(:consume).and_return(result)
    client = instance_double(Discord::Client, send_dm: nil)
    job = Discord::GatewayConnectionJob.new
    allow(job).to receive(:discord_client).and_return(client)

    job.send(:handle_linking, token: "signed-token", author: { "id" => 42, "username" => "alice" })

    expect(Syrus::Host::PlatformIdentityLinking).to have_received(:consume).with(
      token: "signed-token", platform: example.fetch("platform"), external_id: 42, external_handle: "alice"
    )
  end
end
