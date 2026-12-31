require "rails_helper"

RSpec.describe Syrus::KindRegistry do
  def provider(trigger: [], step: [])
    Class.new do
      include Syrus::Plugin::WorkflowKinds

      class_attribute :trigger_attrs, :step_attrs
      self.trigger_attrs = trigger
      self.step_attrs = step

      def self.trigger_kinds = trigger_attrs
      def self.step_kinds = step_attrs
    end
  end

  def register(klass, name: "workflow_plugin")
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: name, version: "1.0.0", provides: { workflow_kinds: klass })
  end

  describe "trigger kinds" do
    let(:attrs) do
      { kind: "plugin_thing", template: "Initial", label: "Plugin thing",
        style: "bg-gray-100", retry_label: nil, feedback_kind: nil, runtime_role: "infrastructure" }
    end

    it "keeps the built-in kinds when no plugin contributes" do
      expect(Workflow::TriggerKind.values).to include("initial", "auto_merge")
    end

    it "adds a plugin-contributed kind" do
      register(provider(trigger: [ attrs ]))

      expect(Workflow::TriggerKind.values).to include("plugin_thing")
      expect(Workflow::TriggerKind.label_for("plugin_thing")).to eq("Plugin thing")
      expect(Workflow::TriggerKind.runtime_role_for("plugin_thing")).to eq("infrastructure")
    end

    it "drops the kind again when the plugin is disabled" do
      register(provider(trigger: [ attrs ]))
      PluginRecord.find_or_create_by!(name: "workflow_plugin").update!(enabled: false, disableable: true)

      expect(Workflow::TriggerKind.values).not_to include("plugin_thing")
    end

    it "refuses to let a plugin shadow a built-in kind" do
      register(provider(trigger: [ attrs.merge(kind: "initial", label: "Hijacked") ]))

      expect(Workflow::TriggerKind.label_for("initial")).to eq("Initial implementation")
    end

    it "ignores a provider that raises rather than losing every kind" do
      broken = Class.new do
        include Syrus::Plugin::WorkflowKinds
        def self.trigger_kinds = raise("boom")
      end
      register(broken, name: "broken_plugin")

      expect(Workflow::TriggerKind.values).to include("initial")
    end
  end

  # Kind lookups run on every Step dispatch and Job validation. The index
  # they read is worked out once per set of entries, not once per lookup,
  # and a plugin's kinds still come and go with the plugin.
  describe "lookup indexes" do
    let(:attrs) do
      { kind: "plugin_step", handler: "Prepare", label: "Plugin step", style: "bg-gray-100", agentic: false }
    end

    it "answers repeated lookups from one index" do
      expect(Step::Kind::REGISTRY.by_key).to equal(Step::Kind::REGISTRY.by_key),
        "every lookup rebuilt the kind index"
    end

    it "builds a new index once a plugin installs kinds, and drops them with the plugin" do
      before_install = Step::Kind::REGISTRY.by_key
      register(provider(step: [ attrs ]))

      expect(Step::Kind::REGISTRY.by_key).not_to equal(before_install)
      expect(Step::Kind.fetch("plugin_step").label).to eq("Plugin step")

      PluginRecord.find_or_create_by!(name: "workflow_plugin").update!(enabled: false, disableable: true)

      expect(Step::Kind.values).not_to include("plugin_step")
      expect(Step::Kind.values).to include("prepare")
    end

    it "lists a plugin's agentic step kind as agentic only while the plugin is active" do
      register(provider(step: [ attrs.merge(kind: "plugin_agent_step", agentic: true) ]))

      expect(Step::KINDS).to include("plugin_agent_step")
      expect(Step::AGENTIC_KINDS).to include("plugin_agent_step")
      expect(Step.new(kind: "plugin_agent_step")).to be_agentic

      PluginRecord.find_or_create_by!(name: "workflow_plugin").update!(enabled: false, disableable: true)

      expect(Step::AGENTIC_KINDS).not_to include("plugin_agent_step")
      expect(Step::KINDS).not_to include("plugin_agent_step")
    end

    it "keeps a derived value until the entries change" do
      registry = Problem::Kind::REGISTRY
      builds = 0
      derive = -> { registry.derive(:spec_count) { |entries| builds += 1; entries.size } }

      first = derive.call
      expect(derive.call).to eq(first)
      expect(builds).to eq(1)
    end

    it "resolves a problem alias from an index kept across lookups" do
      code = Problem::Kind.values.first

      expect(Problem::Kind.resolve(code)).to eq(Problem::Kind.fetch(code))
      expect(Problem::Kind.alias_index).to equal(Problem::Kind.alias_index)
    end
  end

  describe "step kinds" do
    let(:attrs) do
      { kind: "plugin_step", handler: "Prepare", label: "Plugin step", style: "bg-gray-100", agentic: false }
    end

    it "adds a plugin-contributed step kind" do
      register(provider(step: [ attrs ]))

      expect(Step::Kind.values).to include("plugin_step")
      expect(Step::Kind.fetch("plugin_step").label).to eq("Plugin step")
    end

    it "leaves the built-in step kinds intact" do
      register(provider(step: [ attrs ]))

      expect(Step::Kind.values).to include("prepare", "implement", "grader")
    end
  end
end
