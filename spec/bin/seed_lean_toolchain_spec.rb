require "rails_helper"
require "open3"

# bin/seed-lean-toolchain unpacks the Lean toolchain the worker image ships
# into the worker home. The real installer and toolchain are 600 MB, so these
# examples run the script against stand-ins with the same interface: an
# elan-init that installs an `elan`, a plain tar where the image has
# zstd-compressed one, and a `zstd -dc` that reads it back.
RSpec.describe "bin/seed-lean-toolchain" do
  let(:script) { Rails.root.join("bin/seed-lean-toolchain").to_s }
  let(:root) { Dir.mktmpdir("seed-lean") }
  let(:home) { File.join(root, "home") }
  let(:seed) { File.join(root, "seed") }
  let(:tools) { File.join(root, "tools") }
  let(:log) { File.join(root, "calls.log") }
  let(:toolchain_dir) { File.join(home, ".elan/toolchains/leanprover--lean4---v4.36.0") }

  after { FileUtils.rm_rf(root) }

  def write_executable(path, body)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, body)
    File.chmod(0o755, path)
  end

  before do
    FileUtils.mkdir_p(home)
    FileUtils.mkdir_p(seed)
    File.write(File.join(seed, "toolchain"), "leanprover/lean4:v4.36.0\n")
    write_executable(File.join(seed, "elan-init"), <<~SH)
      #!/bin/sh
      echo "elan-init $*" >> #{log}
      mkdir -p "$ELAN_HOME/bin"
      printf 'telemetry = false\\n' > "$ELAN_HOME/settings.toml"
      cat > "$ELAN_HOME/bin/elan" <<'ELAN'
      #!/bin/sh
      echo "elan $*" >> #{log}
      [ "$1" = default ] && printf 'default_toolchain = "%s"\\n' "$2" >> "$ELAN_HOME/settings.toml"
      exit 0
      ELAN
      chmod +x "$ELAN_HOME/bin/elan"
    SH
    release = File.join(root, "release/lean-4.36.0-linux/bin")
    write_executable(File.join(release, "lake"), "#!/bin/sh\n")
    system("tar", "-cf", File.join(seed, "lean-toolchain.tar.zst"), "-C", File.join(root, "release"), "lean-4.36.0-linux",
      exception: true)
    write_executable(File.join(tools, "zstd"), <<~SH)
      #!/bin/sh
      echo "zstd $*" >> #{log}
      [ "$1" = -dc ] && exec cat "$2"
      exit 2
    SH
  end

  def seed!(seed_dir = seed)
    Open3.capture3({ "HOME" => home, "PATH" => "#{tools}:/usr/bin:/bin" }, script, seed_dir)
  end

  def calls = File.exist?(log) ? File.readlines(log, chomp: true) : []

  it "installs elan, unpacks the toolchain where elan looks for it, and makes it the default" do
    _out, err, status = seed!

    expect(status).to be_success, err
    expect(File).to be_executable(File.join(toolchain_dir, "bin/lake"))
    expect(File.read(File.join(home, ".elan/settings.toml"))).to include('default_toolchain = "leanprover/lean4:v4.36.0"')
    expect(Dir.children(File.join(home, ".elan/toolchains"))).to eq([ "leanprover--lean4---v4.36.0" ])
    expect(File).not_to exist(File.join(home, ".elan/.install.lock"))
  end

  it "only checks on a home that already has the toolchain" do
    seed!
    before = calls

    _out, err, status = seed!

    expect(status).to be_success, err
    expect(calls).to eq(before)
  end

  # A pod killed mid-unpack must not leave a toolchain that looks installed.
  it "replaces a half-unpacked toolchain and clears a killed run's staging" do
    seed!
    FileUtils.rm_rf(toolchain_dir)
    FileUtils.mkdir_p(File.join(toolchain_dir, "lib"))
    FileUtils.mkdir_p(File.join(home, ".elan/toolchains/.seed.abc123"))

    _out, err, status = seed!

    expect(status).to be_success, err
    expect(File).to be_executable(File.join(toolchain_dir, "bin/lake"))
    expect(Dir.children(File.join(home, ".elan/toolchains"))).to eq([ "leanprover--lean4---v4.36.0" ])
  end

  it "keeps a default toolchain someone already chose" do
    FileUtils.mkdir_p(File.join(home, ".elan/bin"))
    File.write(File.join(home, ".elan/settings.toml"), "default_toolchain = \"leanprover/lean4:stable\"\n")
    FileUtils.cp(File.join(seed, "elan-init"), File.join(home, ".elan/bin/elan"))

    _out, err, status = seed!

    expect(status).to be_success, err
    expect(File.read(File.join(home, ".elan/settings.toml"))).to eq("default_toolchain = \"leanprover/lean4:stable\"\n")
  end

  it "does nothing in an image without Lean" do
    _out, err, status = seed!(File.join(root, "missing"))

    expect(status).to be_success, err
    expect(File).not_to exist(File.join(home, ".elan"))
  end

  it "waits for another seed holding the lock, then finds the work done" do
    seed!
    before = calls
    lock = File.join(home, ".elan/.install.lock")
    Dir.mkdir(lock)

    # Release the competing seed only when this process enters lock backoff.
    write_executable(File.join(tools, "sleep"), <<~SH)
      #!/bin/sh
      rmdir "#{lock}" || exit 1
      touch "#{root}/waited"
    SH
    _out, err, status = seed!

    expect(File).to exist(File.join(root, "waited"))

    expect(status).to be_success, err
    expect(calls).to eq(before)
  end

  it "takes over a lock its holder abandoned" do
    lock = File.join(home, ".elan/.install.lock")
    FileUtils.mkdir_p(lock)
    old = Time.now - 3600
    File.utime(old, old, lock)

    _out, err, status = seed!

    expect(status).to be_success, err
    expect(File).to be_executable(File.join(toolchain_dir, "bin/lake"))
  end
end
