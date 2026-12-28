# frozen_string_literal: true

require "rails_helper"

RSpec.describe SpecGoToolchain do
  def add_executable(directory, name, body: "exit 0")
    path = File.join(directory, name)
    File.write(path, "#!/bin/sh\n#{body}\n")
    FileUtils.chmod(0o755, path)
  end

  it "prefers go from PATH" do
    Dir.mktmpdir do |directory|
      add_executable(directory, "go")
      add_executable(directory, "mise")

      expect(described_class.command(path: directory)).to eq(["go"])
    end
  end

  it "falls back to mise with the version declared by the CLI module" do
    Dir.mktmpdir do |directory|
      add_executable(directory, "mise")

      expect(described_class.command(path: directory)).to eq(["mise", "exec", "go@1.26.0", "--", "go"])
    end
  end

  it "falls back to mise when go on PATH is a broken shim" do
    Dir.mktmpdir do |directory|
      add_executable(directory, "go", body: "exit 1")
      add_executable(directory, "mise")

      expect(described_class.command(path: directory)).to eq(["mise", "exec", "go@1.26.0", "--", "go"])
    end
  end

  it "fails clearly when neither go nor mise is available" do
    expect { described_class.command(path: "") }
      .to raise_error(RuntimeError, /install go on PATH or install mise/)
  end
end
