require "rails_helper"
require_relative "../support/runtime_records"

# Conformance (formal/ORACLE.md): the fixture enumerates every combination of
# idb/idb_companion availability for two connected, otherwise matching iOS
# workers and all preferred-worker choices. The requirement comes from the
# real provider and selection runs through the real core worker selector.
RSpec.describe "iOS runtime worker routing model conformance" do
  include IosRuntimeRecords

  cases = FormalConformance.cases("ios_runtime_worker_routing")

  def connect_worker(key, idb:, companion:)
    tools = []
    tools << "idb" if idb
    tools << "idb_companion" if companion
    connect_ios_worker(key, tools: tools)
  end

  it "covers every tool-presence and preferred-worker combination" do
    flags = [ true, false ]
    combinations = flags.product(flags, flags, flags, [ 0, 1, 2 ])
    inputs = cases.map { |example| example.values_at("first_idb", "first_companion", "second_idb", "second_companion", "preferred") }
    expect(inputs).to match_array(combinations)
  end

  cases.each do |example|
    first_idb, first_companion, second_idb, second_companion, preferred, selected =
      example.values_at("first_idb", "first_companion", "second_idb", "second_companion", "preferred", "selected")

    it "selects #{selected.inspect} for tool availability #{example.except('selected').inspect}" do
      connect_worker("worker-0", idb: first_idb, companion: first_companion)
      connect_worker("worker-1", idb: second_idb, companion: second_companion)
      preferred_key = { 1 => "worker-0", 2 => "worker-1" }[preferred]

      requirement = Ios::RuntimeSessionProvider.worker_requirements(nil, nil)
      worker = RuntimeRelay::WorkerSelector.select(requirement, prefer: preferred_key)

      expect(worker&.worker_key).to eq(selected && "worker-#{selected}")
    end
  end
end
