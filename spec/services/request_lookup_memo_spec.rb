require "rails_helper"

RSpec.describe RequestLookupMemo do
  def counting_lookup(calls, key = :key, keep: nil)
    described_class.fetch(:lookups, key, keep: keep) do
      calls[key] += 1
      "value #{key}"
    end
  end

  let(:calls) { Hash.new(0) }

  it "computes every lookup again outside a memoized block" do
    2.times { expect(counting_lookup(calls)).to eq("value key") }

    expect(calls[:key]).to eq(2)
    expect(described_class).not_to be_active
  end

  it "computes each key once inside a memoized block" do
    values = described_class.with do
      [ counting_lookup(calls, :a), counting_lookup(calls, :a), counting_lookup(calls, :b) ]
    end

    expect(values).to eq([ "value a", "value a", "value b" ])
    expect(calls).to eq(a: 1, b: 1)
  end

  it "computes a value the keep predicate rejects again" do
    described_class.with do
      2.times { counting_lookup(calls, keep: ->(_value) { false }) }
    end

    expect(calls[:key]).to eq(2)
  end

  it "computes a namespace again after it is forgotten" do
    described_class.with do
      counting_lookup(calls)
      described_class.forget(:lookups)
      counting_lookup(calls)
    end

    expect(calls[:key]).to eq(2)
  end

  it "keeps the outer memo through a nested block and ends it with the outermost one" do
    described_class.with do
      counting_lookup(calls)
      described_class.with { counting_lookup(calls) }
      counting_lookup(calls)
    end
    counting_lookup(calls)

    expect(calls[:key]).to eq(2)
  end

  it "ends the memo when the block raises" do
    expect {
      described_class.with do
        counting_lookup(calls)
        raise ArgumentError, "boom"
      end
    }.to raise_error(ArgumentError, "boom")

    expect(described_class).not_to be_active
    counting_lookup(calls)
    expect(calls[:key]).to eq(2)
  end
end
