require "rails_helper"

RSpec.describe CognitiveReview::PermissionProvider do
  it "authorizes review-note submission through an explicit bounded descriptor" do
    tool = CognitiveReview::McpToolSet.tool_definitions.find { |definition| definition[:name] == "submit_review_notes" }
    descriptor = tool.fetch(:capability_descriptor)

    expect(descriptor).to eq(described_class.capability_descriptor(described_class::OPERATION))
    # The reviewer's own notes are bounded workflow output: essential.
    expect(descriptor).to have_attributes(effects: [ :internal_write ], essential: true)
    expect(descriptor.defaults).not_to be_empty
    expect(descriptor.defaults.values).to all(eq(:ask))
  end
end
