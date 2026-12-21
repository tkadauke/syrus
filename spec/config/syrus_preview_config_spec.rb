require "rails_helper"
require "yaml"
require "open3"
require "tmpdir"

RSpec.describe "Syrus self-preview configuration" do
  let(:repo_root) { Rails.root }
  let(:syrus_yml) do
    YAML.safe_load(
      repo_root.join(".syrus.yml").read,
      aliases: true
    )
  end
  let(:preview_script_path) { repo_root.join("bin/syrus-preview-dev") }
  let(:preview_script) { preview_script_path.read }

  it "starts the Rails preview through the SPA-aware helper" do
    preview_config = syrus_yml.fetch("preview")

    expect(preview_config.fetch("start")).to eq("bin/syrus-preview-dev")
    expect(preview_config.fetch("logs")).to include("log/development.log", "log/vite.log", "log/tailwind.log")
  end

  it "builds frontend assets before starting Rails" do
    expect(preview_script_path).to be_executable
    # Watchers are long-running development processes rather than reliable
    # build-completion signals. Synchronous builds have to come first; the
    # watchers then follow so a live preview still rebuilds on edits.
    expect(preview_script).to include("bin/rails tailwindcss:build")
    expect(preview_script).to include("bin/rails tailwindcss:watch")
    expect(preview_script.index("bin/rails tailwindcss:build"))
      .to be < preview_script.index("bin/rails tailwindcss:watch")
    expect(preview_script).to include("npm run build > log/vite.log")
    expect(preview_script).to include("npm run build -- --watch")
    expect(preview_script.index("npm run build > log/vite.log"))
      .to be < preview_script.index("npm run build -- --watch")
    # CI and isolated graders serve immutable sources for one test run. Keeping
    # both development watchers alive there can race the completed output and
    # contend with Rails while Playwright drives the suite.
    watcher_guard = 'if [ -z "${CI:-}" ] && [ -z "${E2E_ISOLATE:-}" ]; then'
    expect(preview_script).to include(watcher_guard)
    expect(preview_script.index(watcher_guard))
      .to be < preview_script.index("npm run build -- --watch")
    # The Ruby side of the same immutable checkout: no code reloading or debug
    # query logging (config/environments/development.rb), unless overridden.
    static_checkout = 'export SYRUS_DEV_STATIC_CHECKOUT="${SYRUS_DEV_STATIC_CHECKOUT:-1}"'
    expect(preview_script).to include(static_checkout)
    expect(preview_script.index(static_checkout)).to be > preview_script.index("npm run build -- --watch")
    expect(preview_script.index(static_checkout)).to be < preview_script.index("bin/rails server")
    expect(preview_script).to include("wait_for_file app/assets/builds/.vite/manifest.json log/vite.log")
    expect(preview_script).to include("wait_for_file app/assets/builds/tailwind.css log/tailwind.log")

    rails_start_index = preview_script.index("bin/rails server")
    expect(rails_start_index).to be_present
    expect(preview_script.index("wait_for_file app/assets/builds/.vite/manifest.json log/vite.log")).to be < rails_start_index
    expect(preview_script.index("wait_for_file app/assets/builds/tailwind.css log/tailwind.log")).to be < rails_start_index
  end

  # Regression: visual review's Runtime Session already ran the preview when
  # the reviewer started a second one in the same checkout. The script deleted
  # the built manifest first, then the second Rails refused the held pid file,
  # and the running server was left on its loading screen.
  describe "a second start in the same checkout" do
    around do |example|
      Dir.mktmpdir("syrus-preview-dev") do |dir|
        @checkout = Pathname(dir)
        FileUtils.mkdir_p(@checkout.join("app/assets/builds/.vite"))
        FileUtils.mkdir_p(@checkout.join("tmp/pids"))
        FileUtils.mkdir_p(@checkout.join("bin"))
        @checkout.join("app/assets/builds/.vite/manifest.json").write("{}")
        @checkout.join("app/assets/builds/tailwind.css").write("")
        example.run
      end
    end

    def start_preview
      Open3.capture3({ "PATH" => ENV.fetch("PATH") }, "bash", preview_script_path.to_s, chdir: @checkout.to_s)
    end

    it "refuses to start while this checkout's server is running, keeping its assets" do
      @checkout.join("tmp/pids/server.pid").write(Process.pid.to_s)

      _out, err, status = start_preview

      expect(status).not_to be_success
      expect(err).to include("already running in this checkout")
      expect(@checkout.join("app/assets/builds/.vite/manifest.json")).to exist
      expect(@checkout.join("app/assets/builds/tailwind.css")).to exist
    end

    it "does not delete the built assets before rebuilding them" do
      # No bin/rails here, so the first build fails at once; the assets from
      # the previous build must still be on disk.
      _out, _err, status = start_preview

      expect(status).not_to be_success
      expect(@checkout.join("app/assets/builds/.vite/manifest.json")).to exist
      expect(@checkout.join("app/assets/builds/tailwind.css")).to exist
    end
  end
end
