require "rails_helper"

# The repair evidence-hold replay is split into part files so parallel workers
# can run it side by side. A deleted or misnumbered part file would silently
# drop the traces it replays.
RSpec.describe "Main branch repair evidence-hold replay parts" do
  it "replays every part exactly once" do
    files = Pathname(__dir__).join("repair_evidence_hold_conformance").glob("*_spec.rb")
    parts = files.to_h { |file| [ file.basename.to_s, file.read.scan(/\bpart: (\d+), of: (\d+)/).map { |pair| pair.map(&:to_i) } ] }

    expect(parts.values).to all(satisfy("name exactly one part") { |pairs| pairs.size == 1 })
    counts = parts.values.flatten(1).map(&:last).uniq
    expect(counts.size).to eq(1), "the part files disagree on how many parts there are: #{counts.sort.join(', ')}"
    expect(parts.values.flatten(1).map(&:first).sort).to eq((1..counts.first).to_a)
  end
end
