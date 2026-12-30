require "rails_helper"

# Exhaustive conformance over date ordinals 0...9 and positive limits 1...4.
# The caller converts `now` to a local Date before this pure decision; the
# coworkers integration specs cover DST boundaries in that conversion.
RSpec.describe "ScheduledTasks catch-up window model conformance" do
  cases = FormalConformance.cases("scheduled_task_catch_up_window")
  epoch = Date.new(2026, 1, 1)

  it "covers the declared bounded domain" do
    ordinals = (0..9).to_a
    expect(cases.map { |row| row.values_at("first", "yesterday", "limit") })
      .to match_array(ordinals.product(ordinals, (1..4).to_a))
  end

  cases.each do |example|
    first, yesterday, limit = example.values_at("first", "yesterday", "limit")

    it "partitions first=#{first}, yesterday=#{yesterday}, limit=#{limit}" do
      answer = ScheduledTasks::SystemSchedules.catch_up_partition(
        first: epoch + first, yesterday: epoch + yesterday, limit:
      )

      expect(answer.target_dates.map { |date| (date - epoch).to_i }).to eq(example.fetch("targets"))
      expect(answer.skipped_dates.map { |date| (date - epoch).to_i }).to eq(example.fetch("skipped"))
    end
  end
end
