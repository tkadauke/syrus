require "rails_helper"

RSpec.describe ChatLoopScheduler do
  it "qualifies replayed loop instructions with the owner's latest direction" do
    loop_record = instance_double(
      ChatLoop, immediate?: false, interval_seconds: 300, prompt: "Survey every Job", id: 42, cadence: "periodic"
    )

    content = described_class.new(loop_record).send(:iteration_content, loop_record, 3)

    expect(content.fetch("internal_prompt")).to include(
      "Survey every Job", "unless the chat's owner has told you otherwise"
    )
  end
end
