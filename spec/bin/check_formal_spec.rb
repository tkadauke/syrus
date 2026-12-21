require "rails_helper"
require "open3"

# How bin/check-formal finds Lean. The builds themselves are formal CI's job;
# here `lake` and `elan` are stand-ins, so these examples cover only the
# install path: a toolchain the worker image seeded is used as it is, and a
# missing one is installed once, under a lock, however many runs start.
RSpec.describe "bin/check-formal" do
  let(:script) { Rails.root.join("bin/check-formal").to_s }
  let(:root) { Dir.mktmpdir("check-formal") }
  let(:home) { File.join(root, "home") }
  let(:tools) { File.join(root, "tools") }
  let(:log) { File.join(root, "calls.log") }
  let(:toolchain) { Rails.root.join("formal/lean-toolchain").read.strip }
  let(:toolchain_dir) { File.join(home, ".elan/toolchains", toolchain.gsub("/", "--").gsub(":", "---")) }

  after do
    FileUtils.chmod_R("u+w", root)
    FileUtils.rm_rf(root)
  end

  def write_executable(path, body)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, body)
    File.chmod(0o755, path)
  end

  before do
    FileUtils.mkdir_p(home)
    write_executable(File.join(tools, "lake"), "#!/bin/sh\necho \"lake $*\" >> #{log}\n")
    # A slow install, so runs that start together overlap.
    write_executable(File.join(tools, "elan"), <<~SH)
      #!/bin/sh
      echo "elan $*" >> #{log}
      sleep 1
      mkdir -p "#{toolchain_dir}/bin" && cp "#{tools}/lake" "#{toolchain_dir}/bin/lake"
    SH
  end

  def check_formal
    env = {
      "HOME" => home,
      "PATH" => "#{tools}:#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin",
      # The script is deliberately standalone. Do not let the parent RSpec
      # process inject Bundler into its Ruby helper subprocess.
      "RUBYOPT" => nil,
      "RUBYLIB" => nil,
      "BUNDLE_GEMFILE" => nil,
      "BUNDLE_APP_CONFIG" => nil,
      "BUNDLE_PATH" => nil
    }
    Open3.capture3(env, script, "--no-fixtures")
  end

  def installs = File.exist?(log) ? File.readlines(log, chomp: true).grep(/\Aelan /) : []

  it "uses a seeded toolchain without writing to the elan home" do
    write_executable(File.join(toolchain_dir, "bin/lake"), "#!/bin/sh\n")
    FileUtils.chmod_R("a-w", File.join(home, ".elan"))

    out, err, status = check_formal

    expect(status).to be_success, "#{out}\n#{err}"
    expect(installs).to be_empty
    expect(out).to include("Every proof builds")
  end

  it "installs a missing toolchain once when several runs start together" do
    results = Array.new(3) { Thread.new { check_formal } }.map(&:value)

    results.each { |out, err, status| expect(status).to be_success, "#{out}\n#{err}" }
    expect(installs).to eq([ "elan toolchain install #{toolchain}" ])
    expect(File).not_to exist(File.join(home, ".elan/.install.lock"))
  end

  it "takes over an install lock its holder abandoned" do
    lock = File.join(home, ".elan/.install.lock")
    FileUtils.mkdir_p(lock)
    old = Time.now - 3600
    File.utime(old, old, lock)

    out, err, status = check_formal

    expect(status).to be_success, "#{out}\n#{err}"
    expect(installs).to eq([ "elan toolchain install #{toolchain}" ])
  end
end
