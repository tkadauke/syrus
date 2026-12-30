require "rails_helper"

RSpec.describe Syrus::PrecompressedAssetBuilder do
  let(:output_path) { Pathname.new(Dir.mktmpdir("precompressed-assets")) }
  let(:builder) { described_class.new(output_path: output_path) }

  after { FileUtils.rm_rf(output_path) }

  # A PATH-only executable exercises the real process sandbox without
  # requiring the worker to have the Brotli CLI installed.
  def install_brotli(fail_compression: false)
    executable = output_path.join("brotli")
    executable.write(<<~SH)
      #!/bin/sh
      if [ "$1" = "--version" ]; then
        echo probed > "#{output_path}/probe"
        exit 0
      fi
      [ -f "#{output_path}/probe" ] || exit 1
      #{'echo "compression broke" >&2; exit 1' if fail_compression}
      for arg in "$@"; do
        case "$arg" in
          --quality=*) quality="${arg#*=}" ;;
          --output=*) target="${arg#*=}" ;;
          --force) force=yes ;;
          *) source="$arg" ;;
        esac
      done
      [ "$force" = yes ] && [ "$quality" = 11 ] && cat "$source" > "$target"
    SH
    executable.chmod(0o755)
    path = [ output_path, ENV.fetch("PATH") ].join(File::PATH_SEPARATOR)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("PATH").and_return(path)
  end

  it "runs Brotli probes and compression through ProcessRunner" do
    install_brotli
    asset = output_path.join("app.js")
    asset.write("console.log('hello')")
    allow(ProcessRunner).to receive(:new).and_call_original

    written = builder.call

    expect(written).to include(Pathname.new("#{asset}.br"), Pathname.new("#{asset}.gz"))
    expect(output_path.join("app.js.br").read).to eq(asset.read)
    expect(ProcessRunner).to have_received(:new).with(hash_including(
      command: [ "brotli", "--version" ], network: "grader"
    )).at_least(:once)
    expect(ProcessRunner).to have_received(:new).with(hash_including(
      command: a_collection_including("brotli", asset.to_s)
    )).at_least(:once)
  end

  # Regression: these spawns asked for `kind: "generate"`, which makes
  # ProcessRunner a *tracked* spawn -- it writes a SpawnedProcess row and
  # starts the supervisor thread. `assets:precompile` runs during `docker
  # build`, where there is no database, so "is brotli on PATH?" raised
  # ActiveRecord::ConnectionNotEstablished and failed both backend image
  # builds. Compressing an asset is build plumbing; nothing supervises it.
  it "does not register asset compression as a tracked agent spawn" do
    asset = output_path.join("app.js")
    asset.write("console.log('hello')")
    install_brotli

    expect { builder.call }.not_to change(SpawnedProcess, :count)
    expect(output_path.join("app.js.br")).to exist
  end

  # `env: {}` left the sandbox's own minimal PATH, so `brotli` and `node` were
  # found only in /usr/bin or /usr/local/bin -- true of the production image,
  # false of a developer machine where Homebrew installs brotli under
  # /opt/homebrew/bin. Both probes exited 127, brotli_available? went false,
  # and the build produced gzip-only assets without complaining.
  it "gives the compression probe the PATH of the process running the build" do
    install_brotli
    output_path.join("app.js").write("console.log('hello')")

    builder.call

    expect(output_path.join("probe")).to exist
    expect(output_path.join("app.js.br").read).to eq(output_path.join("app.js").read)
  end

  it "preserves the compressor failure message" do
    asset = output_path.join("app.js")
    asset.write("console.log('hello')")
    install_brotli(fail_compression: true)

    expect { builder.call }.to raise_error(RuntimeError) do |error|
      expect(error.message).to include("brotli", asset.to_s, "compression broke")
    end
  end

  it "does not precompress sourcemaps unless the production build explicitly enables them" do
    map = output_path.join("app.js.map")
    map.write("source map")

    expect(builder.call).to be_empty
    expect(Pathname.new("#{map}.gz")).not_to exist
    expect(Pathname.new("#{map}.br")).not_to exist
  end

  it "precompresses explicitly enabled production sourcemaps" do
    map = output_path.join("app.js.map")
    map.write("source map")
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("VITE_BUILD_SOURCEMAP").and_return("true")

    expect(builder.call).to include(Pathname.new("#{map}.gz"), Pathname.new("#{map}.br"))
  end
end
