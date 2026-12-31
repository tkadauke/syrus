require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe CognitumMemory::Store do
  let_it_be(:user) { Factories.user }
  let(:contexts) do
    {
      prompt_context: Syrus::Plugin::MemoryStore::PromptContext.new(user:, repository_ids: []),
      chat_context_lines: Syrus::Plugin::MemoryStore::ChatContext.new(user:, repository_ids: [], byte_budget: 1_000),
      chat_instructions: Syrus::Plugin::MemoryStore::ChatInstructionsContext.new(request_id: nil)
    }
  end
  let(:decline_contexts) do
    {
      prompt_context: Syrus::Plugin::MemoryStore::PromptContext.new(user: nil, repository_ids: []),
      chat_context_lines: Syrus::Plugin::MemoryStore::ChatContext.new(user: nil, repository_ids: [], byte_budget: 0),
      chat_instructions: Syrus::Plugin::MemoryStore::ChatInstructionsContext.new(request_id: :decline)
    }
  end

  it_behaves_like "a valid memory_store provider",
    plugin: "cognitum_memory", provider: "CognitumMemory::Store",
    contexts: -> { contexts }, decline_contexts: -> { decline_contexts }

  it "keeps provider capabilities focused on prompt and chat context" do
    manifest = Syrus::PluginRegistry.all_plugins.find { |plugin| plugin.name == "cognitum_memory" }
    declaration = manifest.family_provides.find { |entry| entry.family == :memory_store }

    expect(declaration.capabilities).to contain_exactly(:prompt_context, :chat_context_lines, :chat_instructions)
  end
end
