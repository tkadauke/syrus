require "rails_helper"

RSpec.describe PreviewLogClient do
  let_it_be(:job) { Factories.job }

  def create_env(**attrs)
    PreviewEnvironment.create!({ job: job, state: "running", internal_host: "10.0.0.5" }.merge(attrs))
  end

  def control_url(env, lines:)
    "http://10.0.0.5:#{PreviewControlServer::PORT}/environments/#{env.id}/logs?lines=#{lines}"
  end

  it "returns parsed logs from the control endpoint" do
    env = create_env
    stub_request(:get, control_url(env, lines: 50)).to_return(
      status: 200,
      headers: { "Content-Type" => "application/json" },
      body: { logs: [ { path: "log/development.log", content: "hi", missing: false } ] }.to_json
    )

    logs = described_class.call(env, lines: 50)

    expect(logs).to contain_exactly(
      have_attributes(path: "log/development.log", content: "hi", missing: false)
    )
  end

  it "forwards the since cursor and parses size/incremental" do
    env = create_env
    since = { "log/development.log" => 4 }
    stub = stub_request(:get, "#{control_url(env, lines: 50)}&#{URI.encode_www_form(since: since.to_json)}").to_return(
      status: 200,
      headers: { "Content-Type" => "application/json" },
      body: { logs: [ { path: "log/development.log", content: "\nc", missing: false, size: 6, incremental: true } ] }.to_json
    )

    logs = described_class.call(env, lines: 50, since: since)

    expect(stub).to have_been_requested
    expect(logs).to contain_exactly(have_attributes(content: "\nc", size: 6, incremental: true))
  end

  it "raises Unavailable when the environment has no internal host" do
    env = create_env(internal_host: nil)

    expect { described_class.call(env, lines: 50) }.to raise_error(described_class::Unavailable)
  end

  it "raises Unavailable when the control endpoint times out" do
    env = create_env
    stub_request(:get, control_url(env, lines: 50)).to_timeout

    expect { described_class.call(env, lines: 50) }.to raise_error(described_class::Unavailable)
  end

  it "raises Unavailable when the control endpoint returns a non-success status" do
    env = create_env
    stub_request(:get, control_url(env, lines: 50)).to_return(status: 500, body: "boom")

    expect { described_class.call(env, lines: 50) }.to raise_error(described_class::Unavailable)
  end
end
