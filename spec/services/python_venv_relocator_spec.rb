require "rails_helper"
require "open3"

RSpec.describe PythonVenvRelocator do
  # Regression: a prepared workspace is built in one directory and graded from
  # a copy somewhere else. A virtualenv's console scripts name their
  # interpreter by absolute path, so pytest in the copy pointed at a .venv that
  # no longer existed and failed to spawn.
  def build_venv(root)
    bin = root.join(".venv", "bin")
    FileUtils.mkdir_p(bin)
    python = bin.join("python")
    python.write("#!/bin/sh\necho \"ran $1\"\n")
    python.chmod(0o755)
    script = bin.join("pytest")
    script.write("#!#{python}\nimport sys\nprint(sys.argv)\n")
    script.chmod(0o755)
    script
  end

  def run_moved(root)
    moved = Pathname.new(Dir.mktmpdir("venv-moved"))
    FileUtils.cp_r("#{root}/.", moved.to_s)
    FileUtils.rm_rf(root)
    Open3.capture2e(moved.join(".venv", "bin", "pytest").to_s)
  rescue Errno::ENOENT => e
    [ e.message, nil ]
  ensure
    FileUtils.rm_rf(moved) if moved
  end

  it "makes a venv console script run from a copy of the tree in another directory" do
    root = Pathname.new(Dir.mktmpdir("venv-built"))
    build_venv(root)

    described_class.relocate!(root)
    output, status = run_moved(root)

    expect(status).to be_success
    expect(output).to include("ran ")
  end

  it "makes uv's long-path shell console script run from a copy of the tree" do
    root = Pathname.new(Dir.mktmpdir("venv-built"))
    script = build_venv(root)
    python = root.join(".venv", "bin", "python")
    script.write(<<~SH)
      #!/bin/sh
      '''exec' '#{python}' "$0" "$@"
      ' '''
      import sys
      print(sys.argv)
    SH

    described_class.relocate!(root)
    output, status = run_moved(root)

    expect(status).to be_success
    expect(output).to include("ran ")
  end

  it "leaves the script failing when it is not relocated" do
    root = Pathname.new(Dir.mktmpdir("venv-built"))
    build_venv(root)

    _output, status = run_moved(root)

    expect(status&.success?).not_to be(true)
  end

  it "rewrites a hardlinked script without changing the file it shares an inode with" do
    root = Pathname.new(Dir.mktmpdir("venv-built"))
    script = build_venv(root)
    shared = Pathname.new(Dir.mktmpdir("venv-shared")).join("pytest")
    File.link(script, shared)

    described_class.relocate!(root)

    expect(shared.read).to start_with("#!#{root.join(".venv", "bin", "python")}\n")
    expect(script.read).to start_with("#!/bin/sh\n")
    expect(script.stat.mode & 0o777).to eq(0o755)
  end

  it "leaves scripts whose interpreter is outside the venv alone" do
    root = Pathname.new(Dir.mktmpdir("venv-built"))
    build_venv(root)
    other = root.join(".venv", "bin", "tool")
    other.write("#!/usr/bin/env python3\nprint(1)\n")

    described_class.relocate!(root)

    expect(other.read).to eq("#!/usr/bin/env python3\nprint(1)\n")
  end
end
