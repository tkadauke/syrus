# Check the modeled inputs independently of fixture order and expected outputs.
# A duplicate must not be able to hide a missing combination.
module FormalFixtureCoverage
  def expect_input_coverage(cases, flags: [], **domains, &reachable)
    axes = flags.index_with { [ false, true ] }.merge(domains.stringify_keys)
    expected = axes.values.first.product(*axes.values.drop(1)).map { |values| axes.keys.zip(values).to_h }
    expected.select!(&reachable) if reachable
    inputs = cases.map { |row| axes.keys.index_with { |key| row.fetch(key) } }
    expect(expected - inputs).to be_empty, -> { "Missing modeled input: #{(expected - inputs).first.inspect}" }
    expect(inputs - expected).to be_empty, -> { "Unexpected modeled input: #{(inputs - expected).first.inspect}" }
    expect(inputs.tally.select { |_, occurrences| occurrences > 1 }).to be_empty
  end

  # Share only the persisted starting state. Each replay gets a savepoint
  # and callers load fresh records so mutations cannot reach the next case.
  def replay_from_baseline
    result = nil
    ActiveRecord::Base.transaction(requires_new: true, joinable: false) do
      result = yield
      raise ActiveRecord::Rollback
    end
    result
  end

  def edge_sets(links)
    (0..links.size).flat_map { |size| links.combination(size).to_a }
  end

  def interleavings(left, right)
    return [ left + right ] if left.empty? || right.empty?

    interleavings(left.drop(1), right).map { |tail| [ left.first, *tail ] } +
      interleavings(left, right.drop(1)).map { |tail| [ right.first, *tail ] }
  end

  def sequences_of(values, lengths)
    lengths.flat_map { |length| values.repeated_permutation(length).to_a }
  end
end

RSpec.configure do |config|
  config.include FormalFixtureCoverage, file_path: %r{/spec/formal/}
end

# Opt in only for replays whose inputs leave plugin enablement unchanged.
# The normal test TTL of zero reloads every plugin for each event on every
# row. The registry clears its cache both before and after each example.
RSpec.shared_context "stable plugin enablement during replay" do
  around do |example|
    Syrus::PluginRegistry.with_plugin_record_cache_ttl(60) { example.run }
  end
end
