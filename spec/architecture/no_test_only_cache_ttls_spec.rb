require "rails_helper"

# A process cache's TTL is the same in every environment. A test-only TTL of
# zero sends every read back to the database -- the plugin record cache alone
# was re-read dozens of times per example -- and it hides the staleness that
# every other process sees in production, so specs pass against behavior no
# deployed process has. Keep the production TTL, invalidate on write, and let
# the spec harness clear the cache between examples (spec/support/process_caches.rb).
RSpec.describe "process cache TTLs" do
  TEST_ONLY_TTL = /\b\w*(?:TTL|ttl)\w*\b.*=.*Rails\.env\.test\?|Rails\.env\.test\?.*\b\w*(?:TTL|ttl)\b/

  it "do not differ in the test environment" do
    offenders = Dir.glob(Rails.root.join("{app,lib,config,plugins/*/app,plugins/*/lib,plugins/*/config}/**/*.rb")).flat_map do |file|
      relative = Pathname(file).relative_path_from(Rails.root).to_s
      File.readlines(file).each_with_index.filter_map do |line, index|
        next if line.lstrip.start_with?("#")

        "#{relative}:#{index + 1}: #{line.strip}" if line.match?(TEST_ONLY_TTL)
      end
    end

    expect(offenders).to be_empty, <<~MSG
      Give these caches their production TTL in the test environment too, and
      clear them between examples in spec/support/process_caches.rb:
        #{offenders.join("\n  ")}
    MSG
  end

  # Guard the guard: the pattern must still catch the shape it was written for.
  it "recognizes a test-only TTL" do
    expect("  CACHE_TTL = Rails.env.test? ? 0.seconds : 5.seconds").to match(TEST_ONLY_TTL)
    expect("  CACHE_TTL = 5.seconds").not_to match(TEST_ONLY_TTL)
  end
end
