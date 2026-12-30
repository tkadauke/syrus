require "rails_helper"

RSpec.describe PluginRuntime::Controls do
  let(:configuration) { PluginRuntime::Configuration.new("SYRUS_PLUGIN_RUNTIME_URL" => "http://plugin-runtime:8080", "SYRUS_PLUGIN_RUNTIME_TOKEN" => "t" * 32) }
  let(:url) { "http://plugin-runtime:8080/v1/services/git-mirror" }
  let(:controls) { described_class.new(configuration: configuration) }
  let(:provider) do
    Class.new do
      def self.service_name = "git-mirror"
      def self.service_spec = { image: "ghcr.io/tkadauke/syrus-plugin-git-mirror:1", internal_port: 8080 }
    end
  end
  let(:entry) { PluginRuntime::DesiredServices::Entry.new(name: "git-mirror", plugin: "git_mirror", provider: provider) }

  around do |example|
    original = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    example.run
  ensure
    Rails.cache = original
  end

  before do
    PluginRecord.find_or_create_by!(name: "plugin_runtime")
    allow(PluginRuntime::DesiredServices).to receive(:all).and_return([ entry ])
  end

  def status(state) = { "service" => "git-mirror", "state" => state, "image" => "ghcr.io/tkadauke/syrus-plugin-git-mirror:1" }

  it "stops a service and holds it so reconciling does not start it again" do
    stub_request(:post, "#{url}/stop").to_return(body: status("stopped").to_json)

    result = controls.stop!("git-mirror")

    expect(result.state).to eq("stopped")
    expect(PluginRuntime::Holds).to be_held("git-mirror")
    expect(PluginRuntime::StatusCache.read("git-mirror").state).to eq("stopped")
  end

  it "starts a service by releasing the hold and ensuring it right away" do
    PluginRuntime::Holds.hold!("git-mirror")
    stub_request(:put, url).with(body: hash_including("plugin" => "git_mirror")).to_return(body: status("running").to_json)

    expect(controls.start!("git-mirror").state).to eq("running")
    expect(PluginRuntime::Holds).not_to be_held("git-mirror")
  end

  it "restarts a service, and ensures it when it has no container" do
    PluginRuntime::Holds.hold!("git-mirror")
    stub_request(:post, "#{url}/restart").to_return(body: status("running").to_json)
    expect(controls.restart!("git-mirror").state).to eq("running")
    expect(PluginRuntime::Holds).not_to be_held("git-mirror")

    stub_request(:post, "#{url}/restart").to_return(status: 404)
    stub_request(:put, url).to_return(body: status("pulling").to_json)
    expect(controls.restart!("git-mirror").state).to eq("pulling")
  end

  it "reads logs with a bounded tail" do
    stub_request(:get, "#{url}/logs").with(query: hash_including("tail" => "5000", "since" => "cursor"))
      .to_return(body: { logs: "lines", cursor: "next" }.to_json)

    expect(controls.logs("git-mirror", tail: 100_000, since: "cursor")).to eq(logs: "lines", cursor: "next")
  end

  it "refuses services no enabled plugin provides" do
    expect { controls.stop!("docker-in-docker") }.to raise_error(described_class::UnknownService)
  end

  # On Kubernetes an operator runs the services; Syrus must not act on them.
  it "refuses every action when services are managed outside Syrus" do
    external = described_class.new(configuration: PluginRuntime::Configuration.new({}))

    %i[stop! start! restart!].each do |action|
      expect { external.public_send(action, "git-mirror") }.to raise_error(described_class::NotManaged)
    end
  end
end
