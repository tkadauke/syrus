require "rails_helper"

RSpec.describe ConnectedAccounts::ProviderDeclaration do
  let(:provider_name) { "ConnectedAccounts::FakeProvider" }
  let(:valid_attributes) do
    {
      provider: provider_name,
      key: "example",
      display_name: "Example",
      capabilities: ConnectedAccounts::Provider::REQUIRED_CAPABILITIES,
      callback_route: "/connected_accounts/callback/example",
      settings_notice: "Configure Example with your own client.",
      settings_notice_i18n_key: "example:settings.provider_notice",
      supports_read_only: true,
      scopes: [
        { key: "records.read", label: "Read records", risk: "low", read_only: true, syrus_capabilities: [ "records.read@v1" ] }
      ]
    }
  end

  it "accepts a complete manifest declaration" do
    declaration = described_class.build(plugin_name: "example_plugin", attributes: valid_attributes)

    expect(declaration).to have_attributes(
      plugin_name: "example_plugin", key: "example", display_name: "Example",
      callback_route: "/connected_accounts/callback/example", supports_read_only: true,
      settings_notice: "Configure Example with your own client.",
      settings_notice_i18n_key: "example:settings.provider_notice"
    )
    expect(declaration.scopes.first).to include("label" => "Read records", "risk" => "low")
    expect(declaration.read_only_scope_keys).to eq([ "records.read" ])
  end

  it "declares token entry and explicit system service identities" do
    declaration = described_class.build(plugin_name: "example_plugin", attributes: valid_attributes.merge(
      authorization_kind: "token", system_service_identities: [ "platform.telegram_delivery" ]
    ))

    expect(declaration).to be_token_authorization
    expect(declaration.system_service_identities).to eq([ "platform.telegram_delivery" ])
  end

  it "distinguishes personal tokens from instance service tokens" do
    declaration = described_class.build(plugin_name: "example_plugin", attributes: valid_attributes.merge(
      authorization_kind: "personal_token"
    ))

    expect(declaration).to be_personal_token_authorization
    expect(declaration).not_to be_token_authorization
    expect(declaration).not_to be_oauth_authorization
  end

  it "requires a binding receiver for declared system identities" do
    provider = Class.new do
      class << self
        ConnectedAccounts::Provider::REQUIRED_CAPABILITIES.each { |capability| define_method(capability) { |_context| } }
        def system_invoke(_context) = nil
      end
    end
    stub_const("ProviderWithoutSystemBinding", provider)

    expect {
      described_class.build(plugin_name: "example_plugin", attributes: valid_attributes.merge(
        provider: "ProviderWithoutSystemBinding", system_service_identities: [ "platform.telegram_delivery" ]))
    }.to raise_error(ArgumentError)
  end

  it "requires a fixed system invocation implementation for declared system identities" do
    provider = Class.new do
      class << self
        ConnectedAccounts::Provider::REQUIRED_CAPABILITIES.each { |capability| define_method(capability) { |_context| } }
        def register_system_access(_identity, _binding) = nil
      end
    end
    stub_const("ProviderWithoutSystemInvocation", provider)

    expect {
      described_class.build(plugin_name: "example_plugin", attributes: valid_attributes.merge(
        provider: "ProviderWithoutSystemInvocation", system_service_identities: [ "platform.telegram_delivery" ]))
    }.to raise_error(ArgumentError)
  end

  it "rejects missing capabilities and malformed manifest fields" do
    invalid_fields = { key: "Not Stable", display_name: "", capabilities: %w[authorization],
      callback_route: "relative", supports_read_only: nil }
    invalid_scope = { label: "", risk: "surprise", syrus_capabilities: [] }

    invalid_fields.each do |field, value|
      expect { described_class.build(plugin_name: "broken", attributes: valid_attributes.merge(field => value)) }
        .to raise_error(ArgumentError), "accepted invalid #{field}"
    end
    invalid_scope.each do |field, value|
      scope = valid_attributes.fetch(:scopes).first.merge(field => value)
      expect { described_class.build(plugin_name: "broken", attributes: valid_attributes.merge(scopes: [ scope ])) }
        .to raise_error(ArgumentError), "accepted invalid scope #{field}"
    end
  end

  it "requires explicit read-only membership when the provider supports read-only connections" do
    attributes = valid_attributes.deep_dup
    attributes[:scopes].first.delete(:read_only)

    expect { described_class.build(plugin_name: "broken", attributes: attributes) }
      .to raise_error(ArgumentError)
  end

  it "rejects a provider method that does not accept exactly one context" do
    stub_const("BrokenContextProvider", Class.new do
      class << self
        def authorization(_first, _second) = nil
        def exchange_code(_context) = nil
        def refresh(_context) = nil
        def revoke(_context) = nil
        def identity(_context) = nil
        def validate(_context) = nil
      end
    end)

    expect {
      described_class.build(plugin_name: "broken", attributes: valid_attributes.merge(provider: "BrokenContextProvider"))
    }.to raise_error(ArgumentError)
  end
end
