require "rails_helper"

RSpec.describe SpecWorld do
  # A bare config.before runs for examples only, so a before_all would build
  # its shared records without that setup (spec/support/spec_world.rb).
  it "holds every unconditional per-example setup of the core spec harness" do
    files = [ Rails.root.join("spec/rails_helper.rb"), *Rails.root.glob("spec/support/**/*.rb") ]
    bare = files.reject { |file| file.basename.to_s == "spec_world.rb" }.flat_map do |file|
      file.each_line.with_index(1).filter_map do |line, number|
        next unless line.match?(/\bconfig\.(?:prepend_|append_)?before(?:\s*\(\s*:(?:each|example)\s*\))?\s*(?:do\b|\{)/)

        "#{file.relative_path_from(Rails.root)}:#{number}"
      end
    end

    expect(bare).to be_empty, "register these with SpecWorld.part instead: #{bare.join(', ')}"
  end
end
