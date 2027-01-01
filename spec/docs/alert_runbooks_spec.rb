require "spec_helper"
require "yaml"

RSpec.describe "Syrus alert runbooks" do
  operations = File.expand_path("../../docs/engineering/operations", __dir__)
  policies = {
    "syrus-invariant-violated.md" => true,
    "syrus-control-plane-queue-stale.md" => true,
    "syrus-no-landings.md" => false,
    "syrus-metrics-absent.md" => false,
    "syrus-recurring-job-stale.md" => false
  }

  it "links each required runbook from the operations index" do
    index = File.read(File.join(operations, "README.md"))
    policies.each_key { |name| expect(index).to include("](runbooks/#{name})") }
  end

  directory = File.join(operations, "runbooks")
  (policies.keys | Dir.glob("**/*.md", base: directory)).each do |name|
    it "#{name} starts with an explicit autonomous investigation policy" do
      contents = File.read(File.join(directory, name))
      header = contents[/\A---\r?\n(.*?)\r?\n---(?:\r?\n|\z)/m, 1]
      expect(header).not_to be_nil, "Start #{name} with YAML front matter between --- lines"
      metadata = YAML.safe_load(header, filename: name)
      expect(metadata).to be_a(Hash)
      policy = metadata.fetch("autonomous-investigation")
      expect(policy).to be(true).or be(false)
      expect(policy).to be(policies.fetch(name)) if policies.key?(name)
    end
  end
end
