require "rails_helper"

RSpec.describe "plugin problem providers", :reset_plugin_registry do
  let(:provider) do
    Class.new do
      include Syrus::Plugin::ProblemProvider
      def self.problem_namespace = "synthetic"
      class_attribute :problem_kinds, default: [
        { code: "synthetic.unavailable", scope: :external, retryable: true, default_remediation: :defer,
          origin: :declared_only }
      ]
    end
  end

  def register_provider
    Syrus::PluginRegistry.register(
      name: "synthetic_problems", version: "1.0.0", default_enabled: true, disableable: true,
      experimental: false, requires_syrus: nil, provides: { problem_provider: provider }
    )
  end

  it "accepts stable namespaced problem codes from a healthy provider" do
    register_provider
    expect(Problem::Kind.fetch("synthetic.unavailable")).to have_attributes(code: "synthetic.unavailable", scope: :external, retryable: true)
  end

  it "rejects problem codes outside the provider namespace" do
    provider.problem_kinds += [
      { code: "unscoped", scope: :run, retryable: false, default_remediation: :fail, origin: :declared_only }
    ]
    register_provider

    expect(Problem::Kind.values).to include("synthetic.unavailable")
    expect(Problem::Kind.values).not_to include("unscoped")
  end
end
