require "rails_helper"
require "support/plugin_registry_http"

RSpec.describe PluginRegistrySearch do
  include PluginRegistryHttp

  around do |example|
    Dir.mktmpdir do |root|
      @root = Pathname(root)
      example.run
    end
  end

  before { allow(SsrfGuard).to receive(:safe_host?).and_call_original }

  def registry(name, releases: true)
    source = PluginRegistry::TransientSource.new("https://#{name}.example.test")
    stub_weather_registry(source, releases: releases)
    source
  end

  def search_for(*sources)
    described_class.new(sources: sources, client_factory: ->(source) {
      root = @root.join(source.cache_key)
      git = GitRunner.new
      # The canonical registry is a Git checkout, even with an HTTPS URL.
      if source.canonical?
        allow(git).to receive(:run) do
          stub_weather_registry(source, checkout: root.join("index"))
          ""
        end
      end
      PluginRegistryClient.new(source: source, cache_root: root, git: git)
    })
  end

  it "merges successful registries and preserves errors per registry" do
    good = registry("good")
    bad = registry("bad", releases: false)
    search = search_for(good, bad)
    expect(search.search.errors).to be_empty
    stub_request(:get, "#{bad.url}/index.json").to_raise(SocketError.new("offline"))

    result = search.search

    expect(result.entries.map(&:name)).to eq([ "acme_weather" ])
    expect(result.errors).to match(bad.name => be_present)
    expect(result.stale).to eq([ bad.name ])
  end

  it "prefers canonical collisions and rejects ambiguous non-canonical matches" do
    canonical = PluginRegistry::TransientSource.new(PluginRegistry::CANONICAL_URL)
    allow(SsrfGuard).to receive(:safe_host?).with(URI(canonical.url).host).and_return(true)
    other = registry("other")
    search = search_for(other, canonical)
    expect(search.resolve(name: "acme_weather").registry_name).to eq(canonical.name)

    third = registry("third")
    ambiguous = search_for(other, third)
    expect { ambiguous.resolve(name: "acme_weather") }.to raise_error(PluginRegistrySearch::AmbiguousRelease) { |error|
      expect(error.registries).to match_array([ other.name, third.name ])
    }
  end

  it "rejects an entry whose source is no longer enabled instead of constructing another client" do
    entry = search_for(registry("removed")).resolve(name: "acme_weather")
    search = described_class.new(sources: [], client_factory: ->(*) { raise "unexpected registry lookup" })

    expect { search.client_for(entry) }.to raise_error(PluginRegistryClient::Error)
  end

  it "keeps healthy results when an environment source has invalid configuration" do
    good = registry("good")
    invalid = PluginRegistry::InvalidEnvironmentSource.new("http://invalid.example.test", "must use HTTPS")

    result = search_for(good, invalid).search

    expect(result.entries.map(&:name)).to eq([ "acme_weather" ])
    expect(result.errors).to eq(invalid.name => invalid.configuration_error)
  end
end
