require "rails_helper"

# Report-only while the recovery inventory is being migrated. The report is
# deliberately complete and stable enough to turn into an enforcement gate
# once every handler has declarations; until then it must not block unrelated
# step-kind additions.
RSpec.describe "step recovery declaration exhaustiveness" do
  DECLARATION = /(?:fail_with!\(|problem_code )[:\s]*:([a-z0-9_]+)/

  def source_codes(handler)
    handler.ancestors.take_while { |ancestor| ancestor != Object }.flat_map do |ancestor|
      methods = ancestor.public_instance_methods(false) + ancestor.protected_instance_methods(false) +
        ancestor.private_instance_methods(false)
      methods.filter_map { |method| ancestor.instance_method(method).source_location&.first }
    end.uniq.flat_map { |path| File.read(path).scan(DECLARATION).flatten }.uniq
  end

  it "reports every registered handler and problem pair that remains undeclared" do
    undeclared = Step::Kind.entries.flat_map do |entry|
      handler = entry.handler_class
      origins = [ :any_run ]
      origins << :agentic if entry.agentic
      origins.concat(handler.recovery_uses)
      codes = Problem::Kind.entries.select { |problem| origins.include?(problem.origin) }.map(&:code)
      codes.concat(source_codes(handler))

      codes.uniq.filter_map do |code|
        "#{entry.kind}:#{code}" if handler.recovery_for(code).equal?(Steps::Base::UNDECLARED)
      end
    end.sort

    warn("[step recovery declarations] undeclared pairs:\n  #{undeclared.join("\n  ")}") if undeclared.any?
    expect(undeclared).to all(match(/\A[^:]+:[a-z0-9_]+\z/))
  end
end
