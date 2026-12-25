require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"
require_relative "../../support/http_stub"

RSpec.describe Monitors::RevisionReader, :monitors do
  let(:body) { { "build" => { "sha" => "abc1234" } } }
  let!(:server) { HttpStub.new { |request| respond(request) } }
  let(:source) { { "method" => "GET", "path" => "/version", "json_path" => "$.build.sha" } }
  let(:target) { create_target(name: "t-#{SecureRandom.hex(3)}", base_url: server.base_url, credential_refs: [], revision_source: source) }

  after { server.stop }
  # The stub server is on localhost; VCR would otherwise refuse the request.
  around { |example| VCR.turned_off { example.run } }

  def respond(_request) = [ 200, { "content-type" => "application/json" }, body ]

  def reason(result) = result.refusals.first.fields[:reason]

  it "reads the revision at the JSON path of the revision source" do
    result = described_class.new.call(target)

    expect(result).to be_ok
    expect(result.value).to eq("abc1234")
    expect(server.requests.map(&:path)).to eq([ "/version" ])
  end

  it "accepts a numeric revision and indexes into lists" do
    server.stop
    @server = HttpStub.new { [ 200, {}, { "builds" => [ 41, 42 ] } ] }
    target = create_target(name: "n-#{SecureRandom.hex(3)}", base_url: @server.base_url, credential_refs: [],
                           revision_source: source.merge("json_path" => "$.builds[1]"))

    expect(described_class.new.call(target).value).to eq("42")
    @server.stop
  end

  it "sends the credential the source names" do
    credential = CredentialStore::Credential.create!(name: "version-token", credential_type: "api_token", scope_type: "instance", payload: "tok-1", created_by: Factories.user)
    target.update!(credential_refs: [ { "name" => "version", "credential" => "version-token", "credential_id" => credential.id } ], revision_source: source.merge("credential" => "version"))

    described_class.new.call(target)

    expect(server.requests.first.headers["authorization"]).to eq("Bearer tok-1")
  end

  it "has no revision to read without a revision source" do
    result = described_class.new.call(build_target(revision_source: nil))

    expect(result.codes).to eq([ :revision_source_missing ])
  end

  it "classifies each failure by the stage that failed" do
    target.update!(revision_source: source.merge("json_path" => "$.build.nope"))
    expect(reason(described_class.new.call(target))).to eq("path_missing")

    target.update!(revision_source: source.merge("json_path" => "$.build"))
    expect(reason(described_class.new.call(target))).to eq("not_a_revision")
  end

  it "refuses a response that is not JSON or not a success" do
    server.stop
    plain = HttpStub.new { [ 200, {}, "ok" ] }
    broken = HttpStub.new { [ 500, {}, "{}" ] }
    [ [ plain, "not_json" ], [ broken, "status_not_ok" ] ].each do |stub, expected|
      target = create_target(name: "x-#{SecureRandom.hex(3)}", base_url: stub.base_url, credential_refs: [], revision_source: source)
      expect(reason(described_class.new.call(target))).to eq(expected)
      stub.stop
    end
  end

  it "refuses a connection failure and a source whose credential cannot be resolved" do
    server.stop
    expect(reason(described_class.new.call(target))).to eq("request_failed")

    target.update!(credential_refs: [ { "name" => "version", "credential" => "missing-credential" } ], revision_source: source.merge("credential" => "version"))
    expect(reason(described_class.new.call(target))).to eq("credential_unresolved")
  end

  it "sends nothing to a host that is not on the allow-list" do
    target.update_columns(allowed_hosts: [ "other.example.com" ])

    expect(reason(described_class.new.call(target))).to eq("host_not_allowed")
    expect(server.requests).to be_empty
  end
end
