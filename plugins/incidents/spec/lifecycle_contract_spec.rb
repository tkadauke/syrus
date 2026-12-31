require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe Incidents::Lifecycle do
  subject(:provider) { described_class }
  let(:contexts) { %i[domain_subscribers callback_providers].index_with { Syrus::Plugin::Context::HookContext.new } }
  let(:decline_contexts) { %i[domain_subscribers callback_providers].index_with { Syrus::Plugin::Context::HookContext.new(enabled: false) } }
  it_behaves_like "a valid lifecycle provider", plugin: "incidents", provider: "Incidents::Lifecycle",
    contexts: -> { contexts }, decline_contexts: -> { decline_contexts }
end
