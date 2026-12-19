require "rails_helper"

RSpec.describe "git force-push leases" do
  it "does not permit force push arguments without a force-with-lease argument" do
    roots = %w[app lib plugins]
    offenders = roots.flat_map { |root| Dir.glob(Rails.root.join(root, "**", "*.{rb,rake}")) }.filter_map do |path|
      source = File.read(path)
      next unless source.match?(/["']push["']/)

      lines = source.lines
      lines.each_with_index.filter_map do |line, index|
        next unless line.match?(/--force(?:["']|\s|,)|["']\+refs/)
        next if line.include?("--force-with-lease")

        statement_start = index.downto([ index - 8, 0 ].max).find do |candidate|
          lines[candidate].match?(/(?:\.run|\b(?:run|write))\s*\(/)
        end || index
        next unless lines[statement_start..index].join.match?(/["']push["']/)

        "#{Pathname(path).relative_path_from(Rails.root)}:#{index + 1}: #{line.strip}"
      end
    end.flatten

    expect(offenders).to be_empty, "force pushes without leases:\n#{offenders.join("\n")}"
  end
end
