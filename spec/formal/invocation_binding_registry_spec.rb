require "rails_helper"

# The two registry premises of InvocationBinding.approval_binds, checked over
# every tool McpToolRegistry registers with a capability descriptor:
#
# * Sensitive: changing any argument a tool declares changes its
#   InvocationFingerprint, so an approve-once lease cannot be spent on a call
#   the owner did not see. `audit_only` lists the reviewed exceptions.
# * Separated: no two tools of one surface share a capability operation, so a
#   lease approved for one tool cannot admit another on equal arguments.
#   `shared_operations` lists the reviewed exceptions.
RSpec.describe "InvocationBinding registry premises" do
  # Arguments that only travel to the owner's own confirmation card as audit
  # text: the card shows what the agent sent, and the operator confirms that.
  let(:audit_only) do
    { "request_workflow_outcome_override" => %w[diagnosis reason remediation_attempted] }
  end

  # NY61: the coworker surface's list_chats and read_chat_messages share
  # chats.read_shared/access_scoped_chats@v1 (InvocationBinding.before_shared_operation).
  let(:shared_operations) do
    { [ :coworker, "chats.read_shared/access_scoped_chats@v1" ] => %w[list_chats read_chat_messages] }
  end

  def sample(schema, depth = 0)
    schema = (schema || {}).deep_stringify_keys
    return schema["enum"].first if schema["enum"].is_a?(Array) && schema["enum"].any?

    case Array(schema["type"]).first
    when "integer" then 7
    when "number" then 7.5
    when "boolean" then true
    when "array" then [ sample(schema["items"], depth + 1) ]
    when "object" then depth > 2 ? {} : (schema["properties"] || {}).to_h { |key, value| [ key, sample(value, depth + 1) ] }
    else "alpha"
    end
  end

  def perturb(schema, value)
    schema = (schema || {}).deep_stringify_keys
    return schema["enum"].find { |item| item != value } if schema["enum"].is_a?(Array) && schema["enum"].size > 1

    case value
    when Integer then value + 1
    when Float then value + 1.0
    when true, false then !value
    when Array then value + [ perturb(schema["items"], value.first) ]
    when Hash then value.merge("conformance_extra" => "x")
    else "#{value}-beta"
    end
  end

  def described_entries
    McpToolRegistry.entries.select { |entry| entry.descriptor.respond_to?(:normalize_fingerprint) }
  end

  it "changes every tool's fingerprint when any declared argument changes" do
    blind = described_entries.uniq(&:tool).filter_map do |entry|
      properties = entry.tool.input_schema.to_h.deep_stringify_keys.fetch("properties", {})
      base = properties.to_h { |key, schema| [ key, sample(schema) ] }
      fingerprint = Permissions::InvocationFingerprint.call(descriptor: entry.descriptor, arguments: base.symbolize_keys)
      unchanged = properties.keys.select do |key|
        changed = base.merge(key => perturb(properties[key], base[key]))
        Permissions::InvocationFingerprint.call(descriptor: entry.descriptor, arguments: changed.symbolize_keys) == fingerprint
      end
      [ entry.tool_name, unchanged.sort ] if unchanged.any?
    end.to_h

    expect(blind).to eq(audit_only)
  end

  it "gives each tool of a surface its own capability operation" do
    shared = described_entries.group_by { |entry| [ entry.surface, entry.descriptor.operation ] }
      .transform_values { |entries| entries.map(&:tool_name).uniq.sort }
      .select { |_key, tools| tools.size > 1 }

    expect(shared).to eq(shared_operations)
  end
end
