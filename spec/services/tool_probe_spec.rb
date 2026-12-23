require "rails_helper"

RSpec.describe ToolProbe do
  it "names the first program a command starts with that is not on PATH" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "present"), "#!/bin/sh\n")
      File.chmod(0o755, File.join(dir, "present"))

      expect(described_class.first_missing("present && xcodegen generate", path: dir)).to eq("xcodegen")
      expect(described_class.first_missing("present --flag", path: dir)).to be_nil
    end
  end

  it "looks through env assignments and wrappers, and probes the tool mise runs" do
    expect(described_class.programs("FOO=1 env BAR=2 xcodegen generate")).to eq(%w[xcodegen])
    expect(described_class.programs("mise exec go@1.26 -- go mod download")).to eq(%w[mise go])
  end

  it "ignores shell builtins" do
    expect(described_class.programs("cd cli && export A=1 && bundle install")).to eq(%w[bundle])
  end
end
