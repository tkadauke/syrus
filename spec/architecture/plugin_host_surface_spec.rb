require "rails_helper"

RSpec.describe "Built-in plugin host surface", :ci_only do
  # A constant may be served on lookup rather than defined (Step::AGENTIC_KINDS
  # reads the live kind registry), so resolving it is what counts.
  def constant_resolves?(constant, name)
    !constant.const_get(name).nil?
  rescue NameError
    false
  end

  def member_exists?(constant, name)
    return true if name.match?(/\A[A-Z]/) && constant_resolves?(constant, name)
    return true if constant.respond_to?(name) || constant.method_defined?(name)
    return true if constant.private_method_defined?(name) || constant.protected_method_defined?(name)
    return true if constant.is_a?(Class) && constant.allocate.respond_to?(name)

    if constant.const_defined?(:ClassMethods, false)
      class_methods = constant.const_get(:ClassMethods, false)
      return true if class_methods.method_defined?(name) || class_methods.private_method_defined?(name) ||
        class_methods.protected_method_defined?(name)
    end

    location = Object.const_source_location(constant.name)&.first
    location && File.read(location).match?(/\b#{Regexp.escape(name.delete_suffix("?").delete_suffix("!"))}\b/)
  rescue TypeError
    false
  end

  it "allows built-in plugins to use only public APIs or explicit exceptions" do
    inventory = Admin::PluginHostSurfaceInventory.new
    findings = Admin::PluginHostSurfaceAudit.new(inventory: inventory).findings

    expect(findings).to eq([]), findings.join("\n")
    expect(inventory.results.map(&:tier).uniq).to all(be_in(%w[public allowlisted]))
  end

  it "keeps every public contract documented and resolvable" do
    expect(Syrus::Host.apis).not_to be_empty
    expect(Syrus::Host.apis.map(&:name)).to all(start_with("Syrus::Host::"))

    failures = Syrus::Host.apis.flat_map do |api|
      constant = api.name.safe_constantize
      next [ "#{api.name} does not resolve" ] unless constant
      next [ "#{api.name} has no summary" ] if api.summary.blank?
      next [ "#{api.name} has invalid since #{api.since.inspect}" ] unless Gem::Version.correct?(api.since)

      api.members.filter_map do |member|
        "#{api.name} is missing #{member}" unless member_exists?(constant, member)
      end
    end

    expect(failures).to eq([]), failures.join("\n")
  end
end
