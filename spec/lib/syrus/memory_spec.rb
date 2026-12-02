require "rails_helper"

RSpec.describe Syrus::Memory, :reset_plugin_registry do
  before do
    PluginRecord.find_or_initialize_by(name: "agent_memory").update!(enabled: false)
  end

  def register_provider(name, provider, capabilities, key: :test_memory, display_name: "Test memory")
    stub_const(provider, Class.new)
    implementation = provider.constantize
    implementation.define_singleton_method(:key) { key }
    implementation.define_singleton_method(:display_name) { display_name }
    yield implementation if block_given?
    stable = capabilities & Syrus::Plugin::Family.fetch(:memory_store).capabilities.filter_map do |capability, contract|
      capability if contract.tier == :stable
    end
    provisional = capabilities - stable
    Syrus::PluginRegistry.register(
      name:, version: "1", default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
      family_provides: [ Syrus::Plugin::FamilyDeclaration.build(
        family: :memory_store, provider:, key:, implements: stable, provisional:
      ) ]
    )
  end

  it "uses the displayed default provider when the user has no stored selection" do
    user = Factories.user
    register_provider("first_memory", "FirstMemoryStore", %i[prompt_context], key: :registered_first,
      display_name: "Zulu memory") do |provider|
      provider.define_singleton_method(:prompt_context) { |_context| "registered first" }
    end
    register_provider("second_memory", "SecondMemoryStore", %i[prompt_context], key: :displayed_first,
      display_name: "Alpha memory") do |provider|
      provider.define_singleton_method(:prompt_context) { |_context| "displayed first" }
    end

    expect(described_class.selected_provider(user:)).to eq("displayed_first")
    expect(described_class.prompt_context(user:, repository_ids: [])).to eq("displayed first")
  end

  it "dispatches through the provider selected by the user" do
    user = Factories.user
    register_provider("first_memory", "FirstMemoryStore", %i[prompt_context], key: :first) do |provider|
      provider.define_singleton_method(:prompt_context) { |_context| "first" }
    end
    register_provider("second_memory", "SecondMemoryStore", %i[prompt_context], key: :second) do |provider|
      provider.define_singleton_method(:prompt_context) { |_context| "second" }
    end

    user.update!(memory_store_provider: "second")

    expect(described_class.prompt_context(user:, repository_ids: [])).to eq("second")
    expect(described_class.providers.map { |provider| provider.fetch(:key) }).to contain_exactly("first", "second")
  end

  it "uses safe absent values rather than another provider when the stored provider is unavailable" do
    user = Factories.user
    register_provider("available_memory", "AvailableMemoryStore", %i[prompt_context], key: :available) do |provider|
      provider.define_singleton_method(:prompt_context) { |_context| "not selected" }
    end
    user.update!(memory_store_provider: "unavailable")

    expect(described_class.selected_provider(user:)).to eq("unavailable")
    expect(described_class.prompt_context(user:, repository_ids: [])).to eq("")
  end

  it "discovers the contract version and only declared partial-provider capabilities" do
    register_provider("partial_memory", "PartialMemoryStore", %i[prompt_context]) do |provider|
      provider.define_singleton_method(:prompt_context) { |_context| "remember this" }
    end

    expect(described_class.contract_version).to eq(1)
    expect(described_class.capabilities).to eq([ :prompt_context ])
    expect(described_class.capability_available?(:prompt_context)).to be(true)
    expect(described_class.capability_available?(:backup_export)).to be(false)
    expect(described_class.prompt_context(user: nil, repository_ids: [])).to eq("remember this")
    expect(described_class.chat_instructions).to eq("")
  end

  it "uses safe absent values when no provider is registered" do
    expect(described_class).not_to be_available
    expect(described_class.prompt_context(user: nil, repository_ids: [])).to eq("")
    expect(described_class.chat_context_lines(user: nil, repository_ids: [], byte_budget: 100)).to eq([])
    expect(described_class.selected_review_memories(user: nil, repository_id: nil, ids: [])).to eq([])
    expect(described_class.backup_export(user: nil, output: StringIO.new)).to be_nil
    expect(described_class.backup_import(user: nil, source: StringIO.new)).to be_nil
    expect(described_class.selective_deletion(user: nil, ids: [])).to be(false)
    expect(described_class.user_purge(user: nil)).to be(false)
  end

  it "withholds a provider that declares a capability without its method" do
    register_provider("invalid_memory", "InvalidMemoryStore", %i[prompt_context])

    expect(described_class.capabilities).to eq([])
    expect(Syrus::PluginRegistry.health.status("invalid_memory").reasons.join).to include("prompt_context")
  end

  it "degrades a failing provider to the operation's safe value" do
    register_provider("failing_memory", "FailingMemoryStore", %i[prompt_context]) do |provider|
      provider.define_singleton_method(:prompt_context) { |_context| raise "store unavailable" }
    end

    expect(described_class.prompt_context(user: nil, repository_ids: [])).to eq("")
  end

  it "purges through the provider identified by the recorded key" do
    calls = []
    register_provider("first_memory", "FirstMemoryStore", %i[user_purge], key: :first) do |provider|
      provider.define_singleton_method(:user_purge) { |_context| calls << :first; true }
    end
    register_provider("recorded_memory", "RecordedMemoryStore", %i[user_purge], key: :recorded) do |provider|
      provider.define_singleton_method(:user_purge) { |_context| calls << :recorded; true }
    end

    expect(described_class.user_purge(user: nil, provider_key: "recorded")).to be(true)
    expect(calls).to eq([ :recorded ])
  end
end
