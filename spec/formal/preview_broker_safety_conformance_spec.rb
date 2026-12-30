require "rails_helper"
require "webmock/rspec"

# Conformance: every categorical combination for one redirected hop is driven
# through the real broker. NetworkGuard parsing/resolution, redirect method
# rewriting and the controller-shaped grant callback all participate.
RSpec.describe "PreviewBrokerSafety model conformance" do
  public_address = IPAddr.new("93.184.216.34").freeze
  cases = FormalConformance.cases("preview_broker_safety")

  before do
    allow(SsrfGuard).to receive(:safe_addresses).and_wrap_original do |original, host|
      host.to_s.end_with?(".example.com") ? [ public_address ] : original.call(host)
    end
  end

  it "covers every redirect safety and authority combination" do
    expect_input_coverage(cases, flags: %w[network_safe redirect_granted same_method same_origin])
  end

  cases.each_with_index do |example, index|
    it "agrees with broker case #{index}" do
      destination_origin = example.fetch("same_origin") ? "https://api.example.com" : "https://other.example.com"
      destination_url = example.fetch("network_safe") ? "#{destination_origin}/done" : "http://127.0.0.1/done"
      status = example.fetch("same_method") ? 307 : 303
      effective_method = example.fetch("same_method") ? :post : :get

      stub_request(:post, "https://api.example.com/start")
        .to_return(status:, headers: { "Location" => destination_url })
      stub_request(effective_method, destination_url).to_return(status: 200, body: "ok") if example.fetch("network_safe")

      accepted = begin
        PreviewSession::Broker::Fetch.new(
          method: "POST",
          url: "https://api.example.com/start",
          authorize_origin: ->(_origin, _method) { example.fetch("redirect_granted") }
        ).call
        true
      rescue PreviewSession::Broker::Fetch::Failure
        false
      end

      expect(accepted).to eq(example.fetch("accepted"))
    end
  end
end
