require "rails_helper"

RSpec.describe Coworkers::OperationLock do
  it "acquires multiple coworker locks in stable id order" do
    acquired = []
    allow(described_class).to receive(:with) do |id, wait:, &block|
      acquired << [ id, wait ]
      block.call
    end

    result = described_class.with_many([ 9, 3, 9, 5 ], wait: 17) { :finished }

    expect(result).to eq(:finished)
    expect(acquired).to eq([ [ 3, 17 ], [ 5, 17 ], [ 9, 17 ] ])
  end
end
