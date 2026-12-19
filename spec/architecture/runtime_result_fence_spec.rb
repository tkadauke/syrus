require "rails_helper"

RSpec.describe "Runtime provider result fencing" do
  tools = %w[launch snapshot inspect input wait capture_artifact]

  tools.each do |name|
    it "routes runtime_#{name} provider output through the shared result fence" do
      source = Rails.root.join("app/services/mcp/tools/runtime_#{name}_tool.rb").read

      matcher = match(/with_provider_call\s*\(/).or match(/with_provider_call\s*\w/)
      expect(source).to(matcher, "runtime_#{name} must return provider results only through with_provider_call")
      expect(source).to match(/\bprovider\.(?:launch|snapshot|inspect|input)\b/)
    end
  end

  it "settles before returning or committing a provider result" do
    source = Rails.root.join("app/services/mcp/tools/runtime_session_tool_support.rb").read
    provider_result = source.index("result = yield(provider)")
    settle = source.index("settled = fence.settle(kind)")
    success = source.index("Mcp::Tools.success(result)")
    commit = source.index("commit&.call(result)")

    expect([ provider_result, settle, commit, success ]).to all(be_a(Integer))
    expect(provider_result).to be < settle
    expect(settle).to be < commit
    expect(commit).to be < success
  end
end
