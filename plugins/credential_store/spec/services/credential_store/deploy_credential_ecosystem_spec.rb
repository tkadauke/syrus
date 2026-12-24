require "rails_helper"

RSpec.describe CredentialStore::DeployCredentialEcosystem do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job_record(repository: repository, user: user) }
  let(:workflow) { Workflows::Deploy.instantiate(job: job) }
  let(:run) { workflow.steps.find_by!(kind: "deploy").runs.first || workflow.steps.find_by!(kind: "deploy").runs.create!(job: job, trigger_kind: "deploy") }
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
        .to raise_error(Syrus::Host::CapabilityValidationError, /credential "zealot-token".*raw-wrapper opt-in missing/)
    end
  end

  context "when the credential is not allowed on the workflow surface" do
    let(:allowed_surfaces) { [ "chat" ] }

    it "is denied" do
      expect { described_class.deploy_credential(context("zealot-token")) }
        .to raise_error(Syrus::Host::CapabilityValidationError, /surface not allowed/)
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
        .to raise_error(Syrus::Host::CapabilityValidationError, /url not allowed/)
    end

    it "denies it for a deploy that names no URL" do
      expect { described_class.deploy_credential(context("zealot-token")) }
        .to raise_error(Syrus::Host::CapabilityValidationError, /url not allowed/)
    end
  end
end
