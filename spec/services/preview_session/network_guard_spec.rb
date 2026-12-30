require "rails_helper"

RSpec.describe PreviewSession::NetworkGuard do
  def code_for(url)
    described_class.origin_for(url)
    nil
  rescue described_class::Forbidden => e
    e.code
  end

  it "names the origin of an external https destination" do
    expect(described_class.origin_for("https://API.Example.com:443/v1/items?q=1")).to eq("https://api.example.com")
    expect(described_class.origin_for("http://example.com:8080/x")).to eq("http://example.com:8080")
  end

  it "rejects non-HTTP schemes" do
    %w[ file:///etc/passwd ftp://example.com javascript:alert(1) data:text/html,hi ws://example.com gopher://example.com ].each do |url|
      expect(code_for(url)).to eq(:scheme_not_allowed), url
    end
  end

  it "rejects localhost, loopback, link-local, private and metadata destinations" do
    %w[
      http://localhost/ http://localhost:3000/ http://app.localhost/ http://127.0.0.1/ http://127.1/ http://0x7f.1/
      http://2130706433/ http://[::1]/ http://[::ffff:127.0.0.1]/ http://169.254.169.254/latest/meta-data
      http://metadata.google.internal/ http://10.0.0.5/ http://172.16.4.4/ http://192.168.1.1/ http://100.64.0.1/
      http://0.0.0.0/ http://[fe80::1]/ http://[fd00::1]/
    ].each do |url|
      expect(code_for(url)).to eq(:forbidden_network), url
    end
  end

  it "rejects credentials embedded in the URL" do
    expect(code_for("https://user:secret@example.com/")).to eq(:credentials_in_url)
  end

  it "rejects the Syrus application host, its subdomains, and every preview origin" do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("SYRUS_APP_HOST").and_return("syrus.example.org")

    expect(code_for("https://syrus.example.org/api/v1/app/chats")).to eq(:syrus_origin)
    expect(code_for("https://evil.syrus.example.org/")).to eq(:syrus_origin)
    expect(code_for("https://preview-panel-3-0123456789abcdef.lvh.me/")).to eq(:syrus_origin)
    expect(code_for("https://syrus.example.org.attacker.test/")).to be_nil
  end

  describe ".resolve!" do
    it "pins to the addresses DNS returned when all are public" do
      allow(Addrinfo).to receive(:getaddrinfo).and_call_original
      allow(Addrinfo).to receive(:getaddrinfo).with("api.example.com", any_args).and_return([ Addrinfo.ip("93.184.216.34") ])

      destination = described_class.resolve!("https://api.example.com/x")

      expect(destination.addresses.map(&:to_s)).to eq([ "93.184.216.34" ])
      expect(destination.origin).to eq("https://api.example.com")
    end

    it "rejects a public-looking name that resolves to a private address" do
      allow(Addrinfo).to receive(:getaddrinfo).and_call_original
      allow(Addrinfo).to receive(:getaddrinfo).with("rebind.example.com", any_args)
        .and_return([ Addrinfo.ip("10.0.0.7") ])

      expect { described_class.resolve!("https://rebind.example.com/") }.to raise_error(described_class::Forbidden) { |e| expect(e.code).to eq(:forbidden_network) }
    end

    it "rejects a name with any private address among several answers" do
      allow(Addrinfo).to receive(:getaddrinfo).and_return([ Addrinfo.ip("93.184.216.34"), Addrinfo.ip("169.254.169.254") ])

      expect { described_class.resolve!("https://mixed.example.com/") }.to raise_error(described_class::Forbidden)
    end
  end
end

RSpec.describe PreviewSession::Capability do
  it "scopes network and form grants to method and origin, not path" do
    get = described_class.parse("network", url: "https://api.example.com/a", method: "get")
    other_path = described_class.parse("network", url: "https://api.example.com/b?x=1", method: "GET")
    post = described_class.parse("network", url: "https://api.example.com/a", method: "POST")
    other_origin = described_class.parse("network", url: "https://api2.example.com/a", method: "GET")

    expect(get).to eq(other_path)
    expect(get).not_to eq(post)
    expect(get).not_to eq(other_origin)
    expect(described_class.parse("form_submit", url: "https://api.example.com/a", method: "POST")).not_to eq(post)
  end

  it "rejects unknown kinds, forbidden methods and forbidden destinations" do
    expect { described_class.parse("root_shell") }.to raise_error(described_class::Invalid, "unknown_capability")
    expect { described_class.parse("network", url: "https://example.com/", method: "TRACE") }.to raise_error(described_class::Invalid, "method_not_allowed")
    expect { described_class.parse("form_submit", url: "https://example.com/", method: "DELETE") }.to raise_error(described_class::Invalid, "method_not_allowed")
    expect { described_class.parse("network", url: "http://169.254.169.254/") }.to raise_error(described_class::Invalid, "forbidden_network")
    expect { described_class.parse("navigate", url: "javascript:alert(1)") }.to raise_error(described_class::Invalid, "scheme_not_allowed")
  end

  it "maps only the device kinds to Permissions-Policy features" do
    expect(described_class::DEVICE_FEATURES).to contain_exactly("camera", "microphone", "geolocation")
    expect(described_class.parse("clipboard_read").device_feature).to be_nil
    expect(described_class.parse("camera").device_feature).to eq("camera")
  end
end
