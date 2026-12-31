require "rails_helper"

# Conformance (formal/ORACLE.md): the fixture spans each administrator-facing
# source class, exact/non-exact host and port, every repository-path category,
# every required-mirror relation, and empty/public/private/forbidden/mixed DNS
# answers. Each example drives Policy#decide and Resolver#resolve, not model-only
# helpers.
RSpec.describe "BuildEgress model conformance" do
  cases = FormalConformance.cases("build_egress")

  def rule(source_class, host, ecosystem:, required: false, path_prefix: "")
    RuntimeImages::BuildNetwork::Policy::Rule.new(
      source_class:, host:, port: 443, path_prefix:, ecosystem:, required:
    )
  end

  def source_rule(source_class)
    case source_class
    when "os_mirror" then rule(source_class, "deb.debian.org", ecosystem: "debian")
    when "language_registry" then rule(source_class, "registry.npmjs.org", ecosystem: "npm")
    when "exact_domain" then rule(source_class, "example.com", ecosystem: "scope")
    when "repository_namespace" then rule(source_class, "github.com", ecosystem: "scope", path_prefix: "/acme/")
    when "internal_mirror" then rule(source_class, "source.corp.example", ecosystem: "scope")
    else raise "unknown source class #{source_class.inspect}"
    end
  end

  def mirror_rule(kind, ecosystem)
    mirror_ecosystem = case kind
    when "all" then ""
    when "other" then "other"
    else ecosystem
    end
    rule("internal_mirror", "mirror.corp.example", ecosystem: mirror_ecosystem, required: kind != "optional")
  end

  def request_path(kind)
    { "absent" => nil, "safe_prefix" => "/acme/widgets.git", "safe_other" => "/other/widgets.git",
      "unsafe" => "/acme/../other/widgets.git" }.fetch(kind)
  end

  def addresses(kind)
    { "empty" => [], "public" => [ "93.184.216.34" ], "private" => [ "10.0.0.7" ],
      "never" => [ "64:ff9b:1::1" ], "mixed" => [ "93.184.216.34", "127.0.0.1" ] }.fetch(kind)
  end

  it "covers the complete categorical fixture domain" do
    expect_input_coverage(cases, flags: %w[host_matches port_matches allow_private],
      source_class: %w[os_mirror language_registry exact_domain repository_namespace internal_mirror],
      mirror: %w[none same other all optional], path: %w[absent safe_prefix safe_other unsafe])
    resolutions = cases.map { |row| row.slice("addresses", "allow_private") }.uniq
    expect_input_coverage(resolutions, flags: %w[allow_private], addresses: %w[empty public private never mixed])
  end

  it "agrees with the policy and resolver for every modeled request" do
    cases.each do |example|
      source = source_rule(example.fetch("source_class"))
      rules = [ source ]
      rules << mirror_rule(example.fetch("mirror"), source.ecosystem) unless example.fetch("mirror") == "none"
      host = example.fetch("host_matches") ? source.host.upcase : "other.example"
      port = example.fetch("port_matches") ? source.port : 80
      decision = RuntimeImages::BuildNetwork::Policy.new(rules).decide(
        host:, port:, path: request_path(example.fetch("path"))
      )
      actual_decision = if decision.allowed?
        "allowed"
      elsif decision.reason == "internal_mirror_required"
        "mirror_required"
      else
        "denied"
      end
      expect(actual_decision).to eq(example.fetch("decision")), -> { "Policy returned #{actual_decision} for #{example.inspect}" }

      resolver = RuntimeImages::BuildNetwork::Resolver.new(lookup: ->(_) { addresses(example.fetch("addresses")) })
      resolved = begin
        resolver.resolve("fixture.example", allow_private: example.fetch("allow_private"))
        true
      rescue RuntimeImages::BuildNetwork::Resolver::Blocked
        false
      end
      expect(resolved).to eq(example.fetch("resolves")), -> { "Resolver returned #{resolved} for #{example.inspect}" }
    end
  end
end
