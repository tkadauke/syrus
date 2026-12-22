require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe CredentialStore::DeployCredentialEcosystem do
  subject { described_class }

  it_behaves_like "a valid ecosystem provider",
    plugin: "credential_store", provider: "CredentialStore::DeployCredentialEcosystem",
    contexts: -> { { deploy_credential: Syrus::Plugin::Context::DeployCredentialContext.new(handle: "zealot-token") } },
    decline_contexts: -> { { deploy_credential: Syrus::Plugin::Context::DeployCredentialContext.new } }
end
