require "rails_helper"

RSpec.describe Syrus::Plugin::PermissionProvider do
  let(:provider) do
    Class.new do
      include Syrus::Plugin::PermissionProvider

      register_resource_scope(
        :example_account,
        normalize: ->(scope, context:) { { id: Integer(scope.fetch(:id)) } },
        label: ->(scope, context:) { "Account #{scope.fetch('id')}" }
      )

      register_capability(
        capability: "example.records@v1",
        operation: "example.records/read@v1",
        presentation: Permissions::CapabilityPresentation.for(
          capability: "example.records@v1", operation: "example.records/read@v1"
        ),
        effects: %i[network_read confidential_read],
        risk: :medium,
        requestable_roles: %w[chat_planner coworker],
        defaults: { chat_planner: :allow, coworker: :ask },
        maximum_autonomy: :job,
        authority_durations: %i[invocation chat_session job],
        maximum_duration: 1.day,
        resource_scope: :example_account,
        classifier: ->(_arguments) { { operation: "example.records/read@v1" } },
        fingerprint_normalizer: ->(arguments) { arguments },
        redactor: ->(arguments) { arguments.except(:secret) }
      )

      register_permission_preset(
        name: "interactive_observer",
        label: "Interactive observer",
        description: "Allow interactive agents to read records.",
        rules: [ {
          capability: "example.records@v1", operation: "example.records/read@v1",
          role: "chat_planner", policy: :allow, resource_scope: {}, constraints: {}
        } ]
      )

      register_authorization_adapter(
        "example.records",
        Class.new do
          def self.permission_descriptor(request) = request
          def self.subject_selector(request) = [ "agent", request.subject_id.to_s ]
        end
      )
    end
  end

  it "registers namespaced authorization adapters without interpreting their domain" do
    adapter = provider.permission_authorization_adapters.fetch("example.records")

    expect(adapter.permission_descriptor(:request)).to eq(:request)
    expect(provider.permission_authorization_adapters).to be_frozen
    expect { provider.register_authorization_adapter("example.records", adapter) }
      .to raise_error(ArgumentError)
    expect { provider.register_authorization_adapter("Not Namespaced", adapter) }
      .to raise_error(ArgumentError)
    expect { provider.register_authorization_adapter("records", adapter) }
      .to raise_error(ArgumentError)
    expect { provider.register_authorization_adapter("example.incomplete", Object.new) }
      .to raise_error(ArgumentError)
  end

  it "registers reusable resource schemas and complete capability contracts" do
    descriptor = provider.capability_descriptor("example.records/read@v1")

    expect(descriptor.resource_scope).to equal(provider.permission_resource_scopes.fetch(:example_account))
    expect(descriptor.effects).to eq(%i[network_read confidential_read])
    expect(descriptor.requestable_roles).to eq(%w[chat_planner coworker])
    # A declared duration list no longer caps authority; breadth_ceilings does.
    expect(descriptor.maximum_autonomy).to eq(:permanent)
    expect(descriptor.authority_durations).to eq(%i[invocation chat_session job permanent])
    expect(descriptor.classify({})).to include(operation: "example.records/read@v1")
    expect(descriptor.normalize_fingerprint(query: "select 1")).to eq(query: "select 1")
    expect(descriptor.redact(secret: "hidden", query: "select 1")).to eq(query: "select 1")
    expect(provider.permission_capability_descriptors).to be_frozen
    expect(provider.permission_resource_scopes).to be_frozen
    expect(descriptor.role_recommendations).to eq("chat_planner" => :allow, "coworker" => :ask)
  end

  it "rejects plugin capabilities without presentation copy" do
    expect { provider.register_capability(**capability_attributes(resource_scope: :example_account).except(:presentation)) }
      .to raise_error(ArgumentError)
  end

  it "renders named presets as complete, inert permission rule drafts" do
    existing_rules = PermissionRule.ids
    preset = provider.permission_preset("interactive_observer")
    draft = preset.render(
      subject_selector_type: "role", subject_selector_id: "interactive_chat",
      subject_repository_id: 12
    ).sole

    expect(draft).to include(
      "capability" => "example.records@v1", "operation" => "example.records/read@v1",
      "role" => "chat_planner", "policy" => "allow", "resource_scope" => {},
      "constraints" => {}, "subject_selector_type" => "role",
      "subject_selector_id" => "interactive_chat", "subject_repository_id" => 12
    )
    expect(provider.permission_presets).to eq("interactive_observer" => preset)
    expect(provider.permission_presets).to be_frozen
    expect(PermissionRule.ids).to match_array(existing_rules)
  end

  it "rejects incomplete, duplicate, or ineligible presets" do
    expect do
      provider.register_permission_preset(
        name: "interactive_observer", label: "Duplicate", description: "Duplicate.",
        rules: [ { capability: "example.records@v1", operation: "example.records/read@v1",
          role: "chat_planner", policy: :allow, resource_scope: {}, constraints: {} } ]
      )
    end.to raise_error(ArgumentError)

    expect do
      provider.register_permission_preset(
        name: "broken", label: "Broken", description: "Incomplete.", rules: [ { policy: :allow } ]
      )
    end.to raise_error(ArgumentError)

    expect do
      provider.register_permission_preset(
        name: "reviewer", label: "Reviewer", description: "Wrong role.",
        rules: [ { capability: "example.records@v1", operation: "example.records/read@v1",
          role: "reviewer", policy: :allow, resource_scope: {}, constraints: {} } ]
      )
    end.to raise_error(ArgumentError)
  end

  it "rejects duplicate scopes, duplicate operations, and unknown scope references" do
    expect { provider.register_resource_scope(:example_account) }
      .to raise_error(ArgumentError)
    expect { provider.register_capability(**provider.capability_descriptor("example.records/read@v1").to_h) }
      .to raise_error(ArgumentError)
    expect { provider.register_capability(**capability_attributes(resource_scope: :missing)) }
      .to raise_error(KeyError)
  end

  it "validates authoring callbacks when registering resource schemas" do
    expect { provider.register_resource_scope(:invalid_authoring, authoring: Object.new) }
      .to raise_error(ArgumentError)
  end

  it "registers scope migrations and validates upgrades through the public provider API" do
    migration = provider.migrate_permission_scope(
      from_operation: "legacy.records/read@v1",
      to_operation: "example.records/read@v1",
      with: ->(scope, context:) { scope }
    )

    expect(provider.permission_scope_migrations).to contain_exactly(migration)
    expect(provider.permission_scope_migrations).to be_frozen
    expect { provider.migrate_permission_scope(
      from_operation: "legacy.records/read@v1",
      to_operation: "example.records/read@v1",
      with: ->(scope, context:) { scope }
    ) }.to raise_error(ArgumentError)
    provider.retire_permission_identifier("example.records/read@v1")
    expect(provider.retired_permission_identifiers).to eq([ "example.records/read@v1" ])
    expect { provider.validate_permission_upgrade!(previous_descriptors: []) }
      .to raise_error(Permissions::CapabilityUpgradeValidator::ValidationError) do |error|
        expect(error.findings.map(&:code)).to include(:retired_identifier_reused)
      end
  end

  def capability_attributes(resource_scope:)
    {
      capability: "other.records@v1", operation: "other.records/read@v1", effects: [ :network_read ], risk: :low,
      presentation: Permissions::CapabilityPresentation.for(capability: "other.records@v1", operation: "other.records/read@v1"),
      requestable_roles: [ "chat_planner" ], defaults: { chat_planner: :ask }, maximum_autonomy: :invocation,
      authority_durations: [ :invocation ], resource_scope: resource_scope, classifier: ->(arguments) { arguments },
      fingerprint_normalizer: ->(arguments) { arguments }, redactor: ->(arguments) { arguments }
    }
  end
end
