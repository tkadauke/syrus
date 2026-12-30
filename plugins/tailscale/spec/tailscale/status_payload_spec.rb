require "rails_helper"

RSpec.describe Tailscale::StatusPayload do
  def stub_remote_status(status)
    allow(Tailscale::RemoteStatus).to receive(:call).and_return(status)
  end

  def stub_auth_key_present(present)
    settings = Syrus::Host::PluginSettings.for("tailscale")
    allow(settings).to receive(:present?).and_call_original
    allow(settings).to receive(:present?).with(:auth_key).and_return(present)
    allow(Syrus::Host::PluginSettings).to receive(:for).and_call_original
    allow(Syrus::Host::PluginSettings).to receive(:for).with("tailscale").and_return(settings)
  end

  describe "#call" do
    context "when the container is not reachable at all" do
      before do
        stub_remote_status(nil)
        stub_auth_key_present(false)
      end

      it "reports the daemon as not running and not connected" do
        expect(described_class.call).to eq(
          daemon_running: false,
          connected: false,
          hostname: nil,
          tailscale_url: nil,
          auth_key_present: false,
          allowed_host: nil,
          allowed_host_configured: false
        )
      end
    end

    context "when the container reports the daemon connected" do
      before do
        stub_remote_status("daemon_running" => true, "connected" => true, "hostname" => "my-box.tail12345.ts.net", "tailscale_ips" => [ "100.64.0.1" ])
        stub_auth_key_present(true)
      end

      it "reports connected status, hostname, and tailscale URL" do
        expect(described_class.call).to eq(
          daemon_running: true,
          connected: true,
          hostname: "my-box.tail12345.ts.net",
          tailscale_url: "https://my-box.tail12345.ts.net",
          auth_key_present: true,
          allowed_host: "my-box.tail12345.ts.net",
          allowed_host_configured: true
        )
      end
    end

    # NY59 (operator decision B): Syrus no longer edits config.hosts at
    # runtime (Rails copies it into host authorization at boot, so those edits
    # never took effect). The page tells the operator the exact host to add to
    # SYRUS_ALLOWED_HOSTS and whether host authorization already accepts it.
    context "with host authorization on" do
      before do
        stub_remote_status("daemon_running" => true, "connected" => true, "hostname" => "my-box.tail12345.ts.net")
        stub_auth_key_present(true)
      end

      it "reports the tailnet host as not yet configured" do
        allow(Rails.application.config).to receive(:hosts).and_return([ "syrus.example.com" ])

        expect(described_class.call).to include(allowed_host: "my-box.tail12345.ts.net", allowed_host_configured: false)
      end

      it "reports it as configured once SYRUS_ALLOWED_HOSTS lists it" do
        allow(Rails.application.config).to receive(:hosts).and_return([ "syrus.example.com", "my-box.tail12345.ts.net" ])

        expect(described_class.call).to include(allowed_host_configured: true)
      end
    end

    it "never adds the tailnet host to config.hosts" do
      stub_remote_status("daemon_running" => true, "connected" => true, "hostname" => "my-box.tail12345.ts.net")
      stub_auth_key_present(true)
      hosts = [ "syrus.example.com" ]
      allow(Rails.application.config).to receive(:hosts).and_return(hosts)

      described_class.call

      expect(hosts).to eq([ "syrus.example.com" ])
    end

    context "when the container is up but the backend is still starting" do
      before do
        stub_remote_status("daemon_running" => true, "connected" => false, "hostname" => "my-box.tail12345.ts.net")
        stub_auth_key_present(true)
      end

      it "is not connected" do
        expect(described_class.call[:connected]).to be(false)
      end

      it "still reports the daemon as running" do
        expect(described_class.call[:daemon_running]).to be(true)
      end
    end
  end
end
