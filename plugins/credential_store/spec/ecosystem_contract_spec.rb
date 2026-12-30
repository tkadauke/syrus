require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe CredentialStore::DeployCredentialEcosystem do
  subject { described_class }

  it_behaves_like "a valid ecosystem provider",
    plugin: "credential_store", provider: "CredentialStore::DeployCredentialEcosystem",
    contexts: lambda {
      user = Factories.user(admin: true)
      caller_context = Syrus::Host::ToolContext.new(surface: :admin, role: nil, user:)
      {
        deploy_credential: Syrus::Plugin::Context::DeployCredentialContext.new(handle: "zealot-token"),
        list_credentials: Syrus::Plugin::Context::CredentialListContext.new(user:),
        database_connections: Syrus::Plugin::Context::DatabaseContext.new(caller_context, "postgresql.admin", ->(_id) { [] })
      }
    },
    decline_contexts: lambda {
      {
        deploy_credential: Syrus::Plugin::Context::DeployCredentialContext.new,
        list_credentials: Syrus::Plugin::Context::CredentialListContext.new,
        database_connections: Syrus::Plugin::Context::DatabaseContext.new(nil, nil, ->(_id) { [] })
      }
    }
end
