require "rails_helper"

# YAML keeps only the last of two identical keys, so a second recurring task
# that reused a name silently replaced the first: the hourly runtime image
# re-evaluation never ran once the six-hourly dispatch reused its key.
RSpec.describe "config/recurring.yml" do
  def duplicate_keys(node, path = [])
    return [] unless node.is_a?(Psych::Nodes::Mapping) || node.respond_to?(:children)

    found = []
    if node.is_a?(Psych::Nodes::Mapping)
      keys = node.children.each_slice(2).map { |key, _| key.value }
      found += keys.tally.select { |_, count| count > 1 }.keys.map { |key| (path + [ key ]).join(".") }
      node.children.each_slice(2) { |key, value| found += duplicate_keys(value, path + [ key.value ]) }
    else
      Array(node.children).each { |child| found += duplicate_keys(child, path) }
    end
    found
  end

  it "defines every recurring task under a unique name" do
    document = Psych.parse_file(Rails.root.join("config/recurring.yml").to_s)

    expect(duplicate_keys(document)).to be_empty
  end
end
