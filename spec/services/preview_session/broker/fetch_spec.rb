require "rails_helper"
require "webmock/rspec"

RSpec.describe PreviewSession::Broker::Fetch do
  PUBLIC_ADDRESS = IPAddr.new("93.184.216.34").freeze

  before do
    allow(SsrfGuard).to receive(:safe_addresses).and_wrap_original do |original, host|
      host.to_s.end_with?(".example.com") ? [ PUBLIC_ADDRESS ] : original.call(host)
    end
  end

  def fetch(url: "https://api.example.com/items", method: "GET", **options)
    described_class.new(method: method, url: url, **options).call
  end

  def failure_code(**args)
    fetch(**args)
    nil
  rescue described_class::Failure => e
    e.code
  end

  it "returns status, an allow-listed set of headers and the body" do
    stub_request(:get, "https://api.example.com/items").to_return(
      status: 200, body: "[1,2]",
      headers: { "Content-Type" => "application/json", "Set-Cookie" => "sid=1", "Content-Security-Policy" => "default-src *", "Refresh" => "0;url=https://x.test", "X-Custom" => "1" }
    )

    result = fetch

    expect(result.status).to eq(200)
    expect(result.body).to eq("[1,2]")
    expect(result.headers.keys).to eq([ "content-type" ])
  end

  it "connects to the vetted address rather than resolving the name again" do
    stub_request(:get, "https://api.example.com/items").to_return(status: 200, body: "ok")
    seen = nil
    allow_any_instance_of(Net::HTTP).to receive(:ipaddr=).and_wrap_original { |original, address| seen = address; original.call(address) }

    fetch

    expect(seen).to eq("93.184.216.34")
  end

  it "never sends Syrus cookies, Authorization or other ambient credentials, even if the page sets them" do
    stub = stub_request(:post, "https://api.example.com/items")
      .with { |request| request.headers.keys.map(&:downcase).none? { |name| %w[ cookie authorization proxy-authorization origin referer x-csrf-token x-forwarded-for ].include?(name) } }
      .to_return(status: 201, body: "")

    fetch(method: "POST", body: Base64.strict_encode64("a=1"), headers: {
      "Cookie" => "_syrus_session=secret", "Authorization" => "Bearer syrus", "Origin" => "https://syrus.test", "Referer" => "https://syrus.test/",
      "X-CSRF-Token" => "abc", "X-Forwarded-For" => "1.2.3.4", "Sec-Fetch-Site" => "same-origin", "Content-Type" => "application/x-www-form-urlencoded", "X-Trace" => "ok"
    })

    expect(stub).to have_been_requested
    expect(WebMock).to have_requested(:post, "https://api.example.com/items").with(headers: { "Content-Type" => "application/x-www-form-urlencoded", "X-Trace" => "ok" }, body: "a=1")
  end

  it "rejects destinations that are forbidden before connecting" do
    %w[ http://127.0.0.1/ http://169.254.169.254/latest/meta-data http://10.0.0.1/ http://localhost/ ftp://example.com/ file:///etc/passwd ].each do |url|
      expect(failure_code(url: url)).to be_in(%i[ forbidden_network scheme_not_allowed ]), url
    end
    expect(a_request(:any, /.*/)).not_to have_been_made
  end

  it "refuses a name that DNS points at a private address" do
    allow(Addrinfo).to receive(:getaddrinfo).and_return([ Addrinfo.ip("192.168.0.9") ])

    expect(failure_code(url: "https://rebinder.test/")).to eq(:forbidden_network)
  end

  describe "redirects" do
    it "follows a redirect within the granted origin and revalidates the hop" do
      stub_request(:get, "https://api.example.com/old").to_return(status: 302, headers: { "Location" => "/new" })
      stub_request(:get, "https://api.example.com/new").to_return(status: 200, body: "moved")

      result = fetch(url: "https://api.example.com/old")

      expect(result.body).to eq("moved")
      expect(result.url).to eq("https://api.example.com/new")
    end

    it "refuses a redirect into a forbidden destination" do
      stub_request(:get, "https://api.example.com/go").to_return(status: 302, headers: { "Location" => "http://169.254.169.254/latest/meta-data/" })

      expect(failure_code(url: "https://api.example.com/go")).to eq(:forbidden_network)
      expect(a_request(:get, /169\.254/)).not_to have_been_made
    end

    it "refuses a redirect to a non-HTTP scheme" do
      stub_request(:get, "https://api.example.com/go").to_return(status: 302, headers: { "Location" => "file:///etc/passwd" })

      expect(failure_code(url: "https://api.example.com/go")).to eq(:scheme_not_allowed)
    end

    it "refuses a redirect to another origin that has no grant of its own" do
      stub_request(:get, "https://api.example.com/go").to_return(status: 302, headers: { "Location" => "https://other.example.com/x" })

      expect(failure_code(url: "https://api.example.com/go")).to eq(:redirect_not_granted)
    end

    it "follows a cross-origin redirect only when that origin is authorized" do
      stub_request(:get, "https://api.example.com/go").to_return(status: 302, headers: { "Location" => "https://other.example.com/x" })
      stub_request(:get, "https://other.example.com/x").to_return(status: 200, body: "ok")

      result = fetch(url: "https://api.example.com/go", authorize_origin: ->(origin, _method) { origin == "https://other.example.com" })

      expect(result.body).to eq("ok")
    end

    it "authorizes a cross-origin hop with the method rewritten by the redirect" do
      stub_request(:post, "https://api.example.com/form").to_return(status: 303, headers: { "Location" => "https://other.example.com/x" })
      stub_request(:get, "https://other.example.com/x").to_return(status: 200, body: "ok")
      seen = []

      post_only = ->(origin, method) { seen << [ origin, method ]; method == "POST" }
      code = begin
        fetch(url: "https://api.example.com/form", method: "POST", authorize_origin: post_only)
        nil
      rescue described_class::Failure => e
        e.code
      end
      expect(code).to eq(:redirect_not_granted)
      expect(seen).to eq([ [ "https://other.example.com", "GET" ] ])

      get_ok = ->(_origin, method) { method == "GET" }
      expect(fetch(url: "https://api.example.com/form", method: "POST", authorize_origin: get_ok).body).to eq("ok")
    end

    it "authorizes a same-origin hop when the redirect rewrites the method" do
      stub_request(:post, "https://api.example.com/form").to_return(status: 303, headers: { "Location" => "/done" })
      stub_request(:get, "https://api.example.com/done").to_return(status: 200, body: "ok")
      seen = []

      expect(failure_code(
        url: "https://api.example.com/form",
        method: "POST",
        authorize_origin: ->(origin, method) { seen << [ origin, method ]; false }
      )).to eq(:redirect_not_granted)
      expect(seen).to eq([ [ "https://api.example.com", "GET" ] ])
    end

    it "gives up on redirect loops" do
      stub_request(:get, "https://api.example.com/loop").to_return(status: 302, headers: { "Location" => "/loop" })

      expect(failure_code(url: "https://api.example.com/loop")).to eq(:too_many_redirects)
    end

    it "turns a redirected POST into a body-less GET" do
      stub_request(:post, "https://api.example.com/form").to_return(status: 303, headers: { "Location" => "/done" })
      stub_request(:get, "https://api.example.com/done").with { |request| request.body.to_s.empty? }.to_return(status: 200, body: "done")

      allow_get = ->(_origin, method) { method == "GET" }
      expect(fetch(url: "https://api.example.com/form", method: "POST", body: Base64.strict_encode64("secret=1"), authorize_origin: allow_get).body).to eq("done")
    end
  end

  describe "size limits" do
    it "rejects a response larger than the cap" do
      stub_request(:get, "https://api.example.com/big").to_return(status: 200, body: "x" * (described_class::MAX_RESPONSE_BYTES + 1))

      expect(failure_code(url: "https://api.example.com/big")).to eq(:response_too_large)
    end

    it "rejects a request body larger than the cap and malformed bodies" do
      expect(failure_code(method: "POST", body: Base64.strict_encode64("x" * (described_class::MAX_REQUEST_BYTES + 1)))).to eq(:request_too_large)
      expect(failure_code(method: "POST", body: "!!not-base64!!")).to eq(:bad_body)
    end
  end

  it "rejects unsupported methods" do
    expect(failure_code(method: "CONNECT")).to eq(:method_not_allowed)
  end

  it "maps timeouts and connection failures to stable codes" do
    stub_request(:get, "https://api.example.com/slow").to_timeout
    stub_request(:get, "https://api.example.com/down").to_raise(Errno::ECONNREFUSED)

    expect(failure_code(url: "https://api.example.com/slow")).to eq(:timeout)
    expect(failure_code(url: "https://api.example.com/down")).to eq(:connection_failed)
  end
end
