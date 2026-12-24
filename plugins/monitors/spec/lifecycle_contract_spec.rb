require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe Monitors::Lifecycle do
  subject(:provider) { described_class }
  let(:contexts) { { callback_providers: Syrus::Plugin::Context::HookContext.new } }
  let(:decline_contexts) { { callback_providers: Syrus::Plugin::Context::HookContext.new(enabled: false) } }
  it_behaves_like "a valid lifecycle provider", plugin: "monitors", provider: "Monitors::Lifecycle",
    contexts: -> { contexts }, decline_contexts: -> { decline_contexts }
end
