require "rails_helper"

RSpec.describe CredentialStore::DeployCredentialEcosystem do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_record(repository: repository, user: user) }
  let(:workflow) { Workflows::Deploy.instantiate(job: job) }
  let(:step) { workflow.steps.find_by!(kind: "deploy") }
  let(:run) { step.runs.first || Factories.run(step:, job:, trigger_kind: "deploy") }
  let(:allowed_tools) { [ "credential.exec" ] }
  let(:allowed_surfaces) { [ "workflow" ] }
  let(:target_constraints) { {} }

  def context(handle, url: nil) = Syrus::Plugin::Context::DeployCredentialContext.new(run: run, handle: handle, url: url)

  before do
    CredentialStore::Credential.create!(
      name: "zealot-token", credential_type: "token", scope_type: "user", scope_id: user.id,
      created_by: user, owner_user: user, payload: "tok-secret-value", safe_metadata: {},
      target_constraints: target_constraints, allowed_surfaces: allowed_surfaces, allowed_tools: allowed_tools
    )
  end

  it "returns the payload for a handle the deploy Run may use and audits the lease" do
    expect(described_class.deploy_credential(context("zealot-token"))).to eq("tok-secret-value")

    event = CredentialStore::CredentialAccessEvent.where(action: "lease").last
    expect(event).to have_attributes(surface: "workflow", tool_name: "credential.exec", result: "allowed", run_id: run.id)
  end

  it "declines an unknown handle so no provider claims it" do
    expect(described_class.deploy_credential(context("missing"))).to be_nil
  end

  it "declines a blank handle" do
    expect(described_class.deploy_credential(context(" "))).to be_nil
  end

  context "when the credential has not opted in to credential.exec" do
    let(:allowed_tools) { [] }

    it "reports a validation error naming the handle instead of leaking the payload" do
      expect { described_class.deploy_credential(context("zealot-token")) }
        .to raise_error(Syrus::Host::CapabilityValidationError) do |error|
          expect(error.message).to include("zealot-token")
          expect(error.message).not_to include("tok-secret-value")
        end
      expect(CredentialStore::CredentialAccessEvent.find_by!(run_id: run.id, result: "denied").denial_reason)
        .to eq("raw-wrapper opt-in missing")
    end
  end

  context "when the credential is not allowed on the workflow surface" do
    let(:allowed_surfaces) { [ "chat" ] }

    it "is denied" do
      expect { described_class.deploy_credential(context("zealot-token")) }
        .to raise_error(Syrus::Host::CapabilityValidationError)
      expect(CredentialStore::CredentialAccessEvent.find_by!(run_id: run.id, result: "denied").denial_reason)
        .to eq("surface not allowed")
    end
  end

  # Regression: a Zealot token restricted to the Zealot host was denied as
  # "url not allowed" on every deploy, because the lease carried no target.
  context "when the credential is restricted to URL prefixes" do
    let(:target_constraints) { { "allowed_url_prefixes" => [ "https://apps.example.com/" ] } }

    it "leases it for a deploy that sends it to an allowed URL" do
      expect(described_class.deploy_credential(context("zealot-token", url: "https://apps.example.com/api/apps/upload")))
        .to eq("tok-secret-value")
    end

    it "denies it for a deploy that sends it elsewhere" do
      expect { described_class.deploy_credential(context("zealot-token", url: "https://evil.example.com/api/apps/upload")) }
        .to raise_error(Syrus::Host::CapabilityValidationError)
      expect(CredentialStore::CredentialAccessEvent.find_by!(run_id: run.id, result: "denied").denial_reason)
        .to eq("url not allowed")
    end

    it "denies it for a deploy that names no URL" do
      expect { described_class.deploy_credential(context("zealot-token")) }
        .to raise_error(Syrus::Host::CapabilityValidationError)
      expect(CredentialStore::CredentialAccessEvent.find_by!(run_id: run.id, result: "denied").denial_reason)
        .to eq("url not allowed")
    end
  end
end

RSpec.describe CredentialStore::DeployCredentialEcosystem, ".list_credentials" do
  let_it_be(:admin) { Factories.user(admin: true) }

  def make(name, type: "token", expires_at: nil, revoked_at: nil)
    CredentialStore::Credential.create!(
      name: name, credential_type: type, scope_type: "user", scope_id: admin.id,
      created_by: admin, owner_user: admin, payload: "secret-#{name}", safe_metadata: {},
      target_constraints: {}, allowed_surfaces: [ "workflow" ], allowed_tools: [], expires_at: expires_at, revoked_at: revoked_at
    )
  end

  def context(**attrs) = Syrus::Plugin::Context::CredentialListContext.new(user: admin, **attrs)

  it "lists active, non-expired credentials with non-secret metadata only" do
    make("live")
    make("stale", expires_at: 1.day.ago)
    make("gone", revoked_at: 1.hour.ago)

    options = described_class.list_credentials(context)

    expect(options.map { |o| o[:name] }).to eq([ "live" ])
    expect(options.first.keys).to match_array(%i[id name credential_type scope description])
    expect(options.to_s).not_to include("secret-live")
  end

  it "filters by credential type and declines without a user" do
    make("a-token")
    make("a-json", type: "json")

    expect(described_class.list_credentials(context(credential_type: "json")).map { |o| o[:name] }).to eq([ "a-json" ])
    expect(described_class.list_credentials(Syrus::Plugin::Context::CredentialListContext.new)).to be_nil
  end
end
