require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe CredentialStore::DeployCredentialEcosystem do
  subject { described_class }

  it_behaves_like "a valid ecosystem provider",
    plugin: "credential_store", provider: "CredentialStore::DeployCredentialEcosystem",
    contexts: -> { { deploy_credential: Syrus::Plugin::Context::DeployCredentialContext.new(handle: "zealot-token"), list_credentials: Syrus::Plugin::Context::CredentialListContext.new(user: Factories.user(admin: true)) } },
    decline_contexts: -> { { deploy_credential: Syrus::Plugin::Context::DeployCredentialContext.new, list_credentials: Syrus::Plugin::Context::CredentialListContext.new } }
end
