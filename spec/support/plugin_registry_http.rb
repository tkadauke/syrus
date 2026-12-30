module PluginRegistryHttp
  def stub_weather_registry(source, releases: true, checkout: nil)
    base = source.url.delete_suffix("/")
    allow(SsrfGuard).to receive(:safe_host?).with(URI(base).host).and_return(true)
    path = "acme_weather/1.0.0.json"
    index = { format_version: 1, trust_store: "trust.json", releases: releases ? [ path ] : [] }
    trust = { publishers: [ { prefix: "acme", label: "verified", fingerprint: "abc" } ] }
    release = {
      name: "acme_weather", version: "1.0.0", description: "Weather", category: "tools", author: "Acme",
      homepage: base, license: "MIT", requires_syrus: ">= 0", package_url: "#{base}/archive.tar.gz",
      package_digest: Digest::SHA256.hexdigest("archive"), signature_url: "#{base}/archive.sig",
      publisher_key_fingerprint: "abc", trust_label_inputs: {}, capability_summary: {}
    }
    { "index.json" => index, "trust.json" => trust, path => release }.each do |file, content|
      if checkout
        checkout.join(file).dirname.mkpath
        checkout.join(file).write(JSON.generate(content))
      else
        stub_request(:get, "#{base}/#{file}").to_return(body: JSON.generate(content))
      end
    end
  end
end
