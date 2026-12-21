require "rails_helper"

# Conformance (formal/ORACLE.md): the fixture spans the finite abstraction
# described in formal/mirrors/BuildEgress.yml. Each row invokes the real
# Policy (including RepositoryNamespace#matches? and displaced?) and Resolver.
RSpec.describe "BuildEgress model conformance" do
  cases = FormalConformance.cases("build_egress")

  def rule(source_class, host:, port:, ecosystem: "npm", required: false, path_prefix: "")
    RuntimeImages::BuildNetwork::Policy::Rule.new(
      source_class:, host:, port:, path_prefix:, ecosystem:, required:
    )
  end

  def source_classes
    {
      "public" => %w[os_mirror language_registry],
      "exact" => %w[source_host artifact_registry exact_domain],
      "namespace" => %w[repository_namespace],
      "internal_mirror" => %w[internal_mirror]
    }
  end

  def rules_for(source, source_class, mirror)
    primary = rule(source_class, host: "declared.example", port: 80,
                   path_prefix: source == "namespace" ? "/acme/" : "")
    extra = case mirror
    when "none" then nil
    when "same" then rule("internal_mirror", host: "mirror.example", port: 443, ecosystem: "npm", required: true)
    when "other" then rule("internal_mirror", host: "mirror.example", port: 443, ecosystem: "pypi", required: true)
    when "global" then rule("internal_mirror", host: "mirror.example", port: 443, ecosystem: "", required: true)
    when "optional" then rule("internal_mirror", host: "mirror.example", port: 443, ecosystem: "npm")
    end
    [ primary, extra ].compact
  end

  def path_for(kind)
    { "absent" => nil, "matching" => "/acme/project", "other" => "/other/project",
      "unsafe" => "/acme/../secret" }.fetch(kind)
  end

  def addresses_for(kinds)
    kinds.map { |kind| { "public" => "93.184.216.34", "private" => "10.0.0.1", "never" => "127.0.0.1" }.fetch(kind) }
  end

  it "covers the declared finite abstraction" do
    expect(cases.size).to eq(1_600)
    expect(cases.map { |item| item.fetch("source") }.uniq).to match_array(%w[public exact namespace internal_mirror])
    expect(cases.map { |item| item.fetch("mirror") }.uniq).to match_array(%w[none same other global optional])
    expect(source_classes.values.flatten).to match_array(RuntimeImages::BuildNetwork::SourceClass.keys)
  end

  it "agrees with the real policy, namespace matcher, displacement, and resolver for every case" do
    cases.each do |example|
      source_classes.fetch(example.fetch("source")).each do |source_class|
        policy = RuntimeImages::BuildNetwork::Policy.new(
          rules_for(example.fetch("source"), source_class, example.fetch("mirror"))
        )
        decision = policy.decide(
          host: example.fetch("host_matches") ? "declared.example" : "other.example",
          port: example.fetch("port_matches") ? 80 : 81,
          path: path_for(example.fetch("path"))
        )
        resolved = begin
          RuntimeImages::BuildNetwork::Resolver.new(lookup: ->(_) { addresses_for(example.fetch("addresses")) })
            .resolve("declared.example", allow_private: decision.allowed? && decision.allow_private)
          true
        rescue RuntimeImages::BuildNetwork::Resolver::Blocked
          false
        end

        aggregate_failures("#{source_class}: #{example.inspect}") do
          expect(decision.allowed?).to eq(example.fetch("policy_allowed"))
          expect(resolved).to eq(example.fetch("resolved"))
          expect(decision.allowed? && resolved).to eq(example.fetch("egress_allowed"))
        end
      end
    end
  end
end
