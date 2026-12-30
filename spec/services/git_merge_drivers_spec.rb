require "rails_helper"
require "tmpdir"

RSpec.describe GitMergeDrivers do
  let(:root) { Pathname.new(Dir.mktmpdir("git-merge-drivers")) }
  let(:git) { GitRunner.new.tap { |runner| runner.run("init", "-q", chdir: root.to_s) } }

  def config(key)
    git.run("config", "--local", "--get-all", key, chdir: root.to_s).lines.map(&:chomp)
  end

  def merge_config
    git.run("config", "--local", "--list", chdir: root.to_s).lines.grep(/\Amerge\./)
  end

  after { FileUtils.rm_rf(root) }

  def attributes(value) = root.join(".gitattributes").write(value)

  def path_prefix = "PATH=#{Shellwords.escape(ENV.fetch('PATH'))}"

  def script(name, executable: true)
    path = root.join("bin", name)
    path.dirname.mkpath
    path.write("#!/bin/sh\n")
    FileUtils.chmod(executable ? 0o755 : 0o644, path)
    path
  end

  it "resolves an underscore attribute to a hyphenated executable" do
    attributes("db/schema.rb merge=ruby_schema\n")
    path = script("merge-ruby-schema")

    result = described_class.register!(git: git, path: root)

    expect(result).to be_registered("ruby_schema")
    expect(config("merge.ruby_schema.driver")).to eq([ "#{path_prefix} #{path.expand_path} %O %A %B" ])
  end

  # Regression: git runs with a cleared environment, so a driver whose
  # interpreter is not on the default PATH failed and every schema merge on a
  # worker surfaced as a conflict.
  it "runs a driver whose interpreter is only on the worker's PATH" do
    tools = Pathname.new(Dir.mktmpdir("merge-driver-tools"))
    tool = tools.join("syrus-merge-probe-sh")
    tool.write("#!/bin/sh\nexec /bin/sh \"$@\"\n")
    FileUtils.chmod(0o755, tool)
    runner = GitRunner.new
    run = ->(*args) { runner.run(*args, chdir: root.to_s) }

    run.call("init", "-q", "-b", "main")
    run.call("config", "user.email", "spec@example.com")
    run.call("config", "user.name", "Spec")
    attributes("version.txt merge=probe\n")
    driver = root.join("bin", "merge-probe")
    driver.dirname.mkpath
    driver.write("#!/usr/bin/env syrus-merge-probe-sh\nprintf 'merged\\n' > \"$2\"\n")
    FileUtils.chmod(0o755, driver)
    root.join("version.txt").write("base\n")
    run.call("add", "-A")
    run.call("commit", "-q", "-m", "base")
    run.call("checkout", "-q", "-b", "theirs")
    root.join("version.txt").write("theirs\n")
    run.call("commit", "-q", "-am", "theirs")
    run.call("checkout", "-q", "main")
    root.join("version.txt").write("ours\n")
    run.call("commit", "-q", "-am", "ours")

    stub_const("ENV", ENV.to_h.merge("PATH" => "#{tools}:#{ENV.fetch('PATH')}"))
    described_class.register!(git: runner, path: root)
    run.call("merge", "-q", "--no-edit", "theirs")

    expect(root.join("version.txt").read).to eq("merged\n")
  ensure
    FileUtils.rm_rf(tools) if tools
  end

  it "prefers an exact-name executable" do
    attributes("file merge=custom_name\n")
    exact = script("merge-custom_name")
    script("merge-custom-name")

    described_class.register!(git: git, path: root)

    expect(config("merge.custom_name.driver")).to eq([ "#{path_prefix} #{exact.expand_path} %O %A %B" ])
  end

  it "warns with the attribute and candidate paths when the executable is missing" do
    attributes("file merge=missing_driver\n")

    allow(Rails.logger).to receive(:warn).and_call_original

    expect(described_class.register!(git: git, path: root).drivers).to be_empty
    expect(Rails.logger).to have_received(:warn).with(include("merge=missing_driver", "merge-missing_driver", "merge-missing-driver"))
    expect(merge_config).to be_empty
  end

  it "rejects driver names that could escape the clone or alter the config key" do
    attributes("a merge=foo/../../../../tmp/evil\nb merge=foo.bar\n")
    allow(Rails.logger).to receive(:warn).and_call_original

    expect(described_class.register!(git: git, path: root).drivers).to be_empty
    expect(Rails.logger).to have_received(:warn).with(include("merge=foo/../../../../tmp/evil", "invalid driver name"))
    expect(Rails.logger).to have_received(:warn).with(include("merge=foo.bar", "invalid driver name"))
    expect(merge_config).to be_empty
  end

  it "does not register a non-executable script" do
    attributes("file merge=locked\n")
    script("merge-locked", executable: false)
    allow(Rails.logger).to receive(:warn)

    expect(described_class.register!(git: git, path: root).drivers).to be_empty
  end

  it "does nothing without .gitattributes" do
    expect(described_class.register!(git: git, path: root).drivers).to be_empty
    expect(merge_config).to be_empty
  end

  it "registers multiple distinct attributes" do
    attributes("a merge=one\nb merge=two\nc merge=one\n")
    script("merge-one")
    script("merge-two")

    expect(described_class.register!(git: git, path: root).drivers.keys).to contain_exactly("one", "two")
  end

  it "is idempotent" do
    attributes("file merge=stable\n")
    script("merge-stable")

    described_class.register!(git: git, path: root)
    original = merge_config
    described_class.register!(git: git, path: root)

    expect(config("merge.stable.name").sole).to be_present
    expect(config("merge.stable.driver").sole).to include("merge-stable")
    expect(merge_config).to eq(original)
  end
end
