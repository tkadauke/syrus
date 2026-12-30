require "rails_helper"

RSpec.describe Syrus::PrecompressedAssetServer do
  around do |example|
    Dir.mktmpdir do |directory|
      @root = Pathname.new(directory)
      (@root / "assets").mkpath
      example.run
    end
  end

  def request(app, path = "/assets/app.js")
    status, headers, body = app.call(Rack::MockRequest.env_for(path))
    [ status, headers, body.each.to_a.join ]
  end

  it "reuses cached bytes, size, and digest while the asset is unchanged" do
    path = @root / "assets/app.js"
    path.binwrite("first asset")
    app = described_class.new(->(_env) { [ 404, {}, [] ] }, root: @root, prefix: "/assets")
    first = request(app)
    expect(first.last).to eq("first asset")
    expect(first[1][Rack::CONTENT_LENGTH]).to eq(first.last.bytesize.to_s)
    expect(first[1][Rack::ETAG]).to eq(%("#{Digest::SHA256.hexdigest(first.last)}"))

    # A warm request must neither reread the file nor recompute its digest.
    allow(File).to receive(:binread).and_call_original
    allow(Digest::SHA256).to receive(:hexdigest).and_call_original
    expect(request(app)).to eq(first)
    expect(File).not_to have_received(:binread).with(path.to_s, any_args)
    expect(Digest::SHA256).not_to have_received(:hexdigest).with(first.last)
  end

  it "refreshes cached metadata and bytes when the asset mtime changes" do
    path = @root / "assets/app.js"
    path.binwrite("first asset")
    original_mtime = path.mtime
    app = described_class.new(->(_env) { [ 404, {}, [] ] }, root: @root, prefix: "/assets")
    _status, first_headers, first_body = request(app)

    path.binwrite("second asset with a different size")
    File.utime(original_mtime + 1, original_mtime + 1, path)
    _status, second_headers, second_body = request(app)

    expect(second_body).to eq("second asset with a different size")
    expect(second_body).not_to eq(first_body)
    expect(second_headers[Rack::CONTENT_LENGTH]).to eq(second_body.bytesize.to_s)
    expect(second_headers[Rack::ETAG]).not_to eq(first_headers[Rack::ETAG])
  end

  # Regression: during a rolling deploy a page from the new release asks an
  # old pod for a chunk it does not have. That 404 left the cache lifetime to
  # the browser, and Safari replayed it after the rollout until its cache was
  # emptied, leaving the page broken.
  it "forbids caching an asset it cannot serve" do
    app = described_class.new(->(_env) { [ 404, { "content-type" => "text/html" }, [ "missing" ] ] }, root: @root, prefix: "/assets")

    status, headers, = request(app, "/assets/spa-Next-ZZZZ.digested.js")

    expect(status).to eq(404)
    expect(headers["cache-control"]).to eq("no-store")
  end

  it "replaces a cacheable header on a failed asset answer" do
    downstream = ->(_env) { [ 404, { "Cache-Control" => "public, max-age=31556952" }.freeze, [] ] }
    app = described_class.new(downstream, root: @root, prefix: "/assets")

    _status, headers, = request(app, "/assets/spa-Next-ZZZZ.digested.js")

    expect(headers).not_to have_key("Cache-Control")
    expect(headers["cache-control"]).to eq("no-store")
  end

  it "leaves requests outside the asset prefix alone" do
    app = described_class.new(->(_env) { [ 404, {}, [] ] }, root: @root, prefix: "/assets")

    _status, headers, = request(app, "/missing-page")

    expect(headers).not_to have_key("cache-control")
  end
end
