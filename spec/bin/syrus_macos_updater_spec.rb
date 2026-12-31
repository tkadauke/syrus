# frozen_string_literal: true

require "json"
require "open3"
require "tmpdir"
require "timeout"
require "spec_helper"

RSpec.describe "native macOS worker updater" do
  let(:root) { File.expand_path("../..", __dir__) }
  let(:script) { File.join(root, "bin/syrus-macos-updater") }

  # The host's PATH, for the system tools the updater shells out to. Entries
  # with spaces are dropped: the updater sources worker.env as a shell file,
  # so an unquoted value with a space (a developer PATH holding
  # "Application Support" or "Visual Studio Code") failed every example. The
  # operator-written worker.env on a real Mac defaults to
  # /usr/bin:/bin:/usr/sbin:/sbin.
  def host_path
    ENV.fetch("PATH").split(":").reject { |entry| entry.include?(" ") }.join(":")
  end

  def write_executable(path, body)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, body)
    File.chmod(0o755, path)
  end

  def make_artifact(dir, sha:, command_log: nil)
    release_root = File.join(dir, "artifact-root")
    FileUtils.mkdir_p(File.join(release_root, "bin"))
    File.write(File.join(release_root, "GIT_SHA"), "#{sha}\n")
    File.write(File.join(release_root, ".ruby-version"), "#{pinned_ruby}\n")
    File.write(File.join(release_root, ".node-version"), "#{pinned_node}\n")
    FileUtils.cp(File.join(root, "bin/macos-runtime-env"), File.join(release_root, "bin/macos-runtime-env"))
    FileUtils.mkdir_p(File.join(release_root, "config"))
    FileUtils.cp(File.join(root, "config/macos_worker_toolchain.env"), File.join(release_root, "config/macos_worker_toolchain.env"))
    File.write(File.join(release_root, "package.json"), "{}\n")
    File.write(File.join(release_root, "package-lock.json"), %({"lockfileVersion":3,"packages":{}}\n))
    check_body = if command_log
      "#!/usr/bin/env bash\nprintf 'check %s\\n' \"$*\" >> #{command_log.inspect}\n"
    else
      "#!/usr/bin/env bash\nexit 0\n"
    end
    write_executable(File.join(release_root, "bin/macos-worker-check"), check_body)
    write_executable(File.join(release_root, "bin/syrus-macos-updater"), "#!/usr/bin/env bash\nexit 0\n")
    artifact = File.join(dir, "worker.tar.gz")
    system("tar", "-C", dir, "-czf", artifact, "artifact-root")
    artifact
  end

  def sha256(path)
    stdout, status = Open3.capture2("shasum", "-a", "256", path)
    expect(status).to be_success
    stdout.split.first
  end

  def signing_key(dir)
    private_key = File.join(dir, "update-private.pem")
    public_key = File.join(dir, "update-public.pem")
    system("openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", private_key,
      out: File::NULL, err: File::NULL)
    system("openssl", "pkey", "-in", private_key, "-pubout", "-out", public_key, out: File::NULL, err: File::NULL)
    [ private_key, public_key ]
  end

  def signature(path, private_key)
    raw_signature = File.join(File.dirname(path), "artifact.sig")
    system("openssl", "dgst", "-sha256", "-sign", private_key, "-out", raw_signature, path)
    [ File.binread(raw_signature) ].pack("m0")
  end

  def write_metadata(path, artifact:, sha:, artifact_sha: sha256(artifact), artifact_signature: nil, retention_count: 2, drain: nil)
    private_key, public_key = signing_key(File.dirname(path))
    artifact_signature ||= signature(artifact, private_key)
    payload = {
      enabled: true,
      retention_count: retention_count,
      drain: drain,
      desired: {
        version: "1.2.3",
        git_sha: sha,
        artifact_url: "file://#{artifact}",
        artifact_sha256: artifact_sha,
        artifact_signature: artifact_signature,
        artifact_name: File.basename(artifact)
      }
    }.compact
    File.write(path, JSON.generate(payload))
    public_key
  end

  let(:pinned_ruby) { "3.4.10" }
  let(:pinned_node) { "22.23.5" }

  # Stands in for mise: "installs" a Ruby or Node that reports the requested
  # version to the helper's version probe. The fake Ruby hands every other
  # invocation (the updater's own scripts) to the real Ruby running this spec.
  def toolchain_pin(key)
    File.read(File.join(root, "config/macos_worker_toolchain.env"))[/^#{key}=(.+)$/, 1]
  end

  # The toolchain is downloaded over HTTPS in production. Here the pinned mise
  # and MySQL client are already installed under the tools root -- as on a host
  # that ran an earlier release -- so the helper's checks find them in place.
  def install_fake_tools(dir)
    tools = File.join(dir, "tools")
    mise_version = toolchain_pin("MISE_VERSION")
    mysql_version = toolchain_pin("MYSQL_CLIENT_VERSION")
    write_fake_mise(dir, File.join(tools, "mise", mise_version, "bin", "mise"), mise_version)
    mysql = File.join(tools, "mysql-client", mysql_version)
    write_executable(File.join(mysql, "bin", "mysql_config"), "#!/usr/bin/env bash\necho #{mysql_version}\n")
    FileUtils.mkdir_p(File.join(mysql, "lib"))
    FileUtils.touch(File.join(mysql, "lib", "libmysqlclient.24.dylib"))
    install_fake_browser_tools(tools)
    install_fake_xcodegen(tools)
    tools
  end

  # XcodeGen as bin/macos-runtime-env installs it: the release archive's bin/
  # and share/xcodegen, under one prefix per pinned version.
  def install_fake_xcodegen(tools_root)
    version = toolchain_pin("XCODEGEN_VERSION")
    prefix = File.join(tools_root, "xcodegen", version)
    FileUtils.mkdir_p([ File.join(prefix, "bin"), File.join(prefix, "share", "xcodegen", "SettingPresets") ])
    File.write(File.join(prefix, "bin", "xcodegen"), "#!/usr/bin/env bash\necho Version: #{version}\n")
    File.chmod(0o755, File.join(prefix, "bin", "xcodegen"))
    prefix
  end

  # The browser tools as bin/macos-runtime-env installs them: one prefix per
  # pinned Playwright + @playwright/mcp pair, with `chromium-headless-shell` linking into
  # Playwright's browsers directory.
  def install_fake_browser_tools(tools_root)
    playwright = toolchain_pin("PLAYWRIGHT_VERSION")
    mcp = toolchain_pin("PLAYWRIGHT_MCP_VERSION")
    prefix = File.join(tools_root, "playwright", "#{playwright}-mcp-#{mcp}")
    { "playwright" => playwright, "@playwright/mcp" => mcp }.each do |package, version|
      FileUtils.mkdir_p(File.join(prefix, "lib", "node_modules", package))
      File.write(File.join(prefix, "lib", "node_modules", package, "package.json"), %({\n  "name": "#{package}",\n  "version": "#{version}"\n}\n))
    end
    FileUtils.mkdir_p(File.join(prefix, "bin"))
    File.write(File.join(prefix, "bin", "playwright-mcp"), "#!/usr/bin/env bash\nexit 0\n")
    File.chmod(0o755, File.join(prefix, "bin", "playwright-mcp"))
    browser = File.join(prefix, "ms-playwright", "chromium_headless_shell-1", "chrome-headless-shell-mac-arm64", "chrome-headless-shell")
    FileUtils.mkdir_p(File.dirname(browser))
    File.write(browser, "#!/usr/bin/env bash\nexit 0\n")
    File.chmod(0o755, browser)
    File.symlink("ms-playwright/chromium_headless_shell-1/chrome-headless-shell-mac-arm64/chrome-headless-shell",
      File.join(prefix, "chromium-headless-shell"))
    prefix
  end


  def write_fake_mise(dir, path = File.join(dir, "fake-mise"), version = "0.0.0")
    write_executable(path, <<~BASH)
      #!/usr/bin/env bash
      [[ "$1" == "--version" ]] && { echo "#{version} macos-arm64"; exit 0; }
      [[ "$1" == "install" ]] || exit 2
      tool="${2%@*}"
      version="${2#*@}"
      bin="$MISE_DATA_DIR/installs/$tool/$version/bin"
      mkdir -p "$bin"
      printf '%s\n' "$tool@$version" >> #{File.join(dir, "mise-installs.log").inspect}
      if [[ "$tool" == "node" ]]; then
        printf '#!/usr/bin/env bash\necho v%s\n' "$version" > "$bin/node"
        chmod 755 "$bin/node"
        exit 0
      fi
      cat > "$bin/ruby" <<RUBY
      #!/usr/bin/env bash
      if [[ "\\$1" == "-e" && "\\$2" == "print RUBY_VERSION" ]]; then printf '%s' "$version"; exit 0; fi
      exec #{RbConfig.ruby.inspect} "\\$@"
      RUBY
      chmod 755 "$bin/ruby"
    BASH
    path
  end

  def write_env(path, metadata:)
    dir = File.dirname(metadata)
    File.write(path, <<~ENV)
      SYRUS_MACOS_RUBIES_ROOT=#{File.join(dir, "rubies")}
      SYRUS_MACOS_TOOLS_ROOT=#{install_fake_tools(dir)}
      SYRUS_MACOS_SYSTEM_PATH=#{File.join(dir, "bin")}:#{host_path}
      SYRUS_UPDATE_METADATA_URL=file://#{metadata}
      SYRUS_MACOS_UPDATE_PUBLIC_KEY_FILE=#{File.join(File.dirname(metadata), "update-public.pem")}
      SYRUS_MACOS_UPDATE_ALLOW_FILE_URLS=1
      SYRUS_APP_HOST=https://syrus.example.test
      SYRUS_WORKER_POOL_NAME=macos-xcode
      SYRUS_WORKER_STORAGE_KEY=mac-mini-a
    ENV
  end

  def stub_prepare_commands(dir)
    bin_dir = File.join(dir, "bin")
    write_executable(File.join(bin_dir, "bundle"), "#!/usr/bin/env bash\nexit 0\n")
    write_executable(File.join(bin_dir, "npm"), "#!/usr/bin/env bash\nexit 0\n")
    bin_dir
  end

  it "passes worker identity when polling the Syrus metadata endpoint" do
    Dir.mktmpdir do |raw_dir|
      # macOS symlinks /var to /private/var, so mktmpdir hands back an
      # unresolved path while File.realpath (and the updater's own `pwd -P`)
      # report the resolved one. Resolve once here so every path derived below
      # is in the same namespace as what we compare it against.
      dir = File.realpath(raw_dir)
      env_file = File.join(dir, "worker.env")
      data_root = File.join(dir, "data")
      request_file = File.join(dir, "request.txt")
      FileUtils.mkdir_p(data_root)
      File.write(File.join(data_root, ".syrus-worker-storage-id"), "storage a\n")
      File.write(env_file, <<~ENV)
        SYRUS_APP_HOST=https://syrus.example.test/
        SYRUS_DATA_ROOT=#{data_root}
      ENV
      bin_dir = stub_prepare_commands(dir)
      write_executable(File.join(bin_dir, "curl"), <<~BASH)
        #!/usr/bin/env bash
        printf '%s\\n' "$*" > "#{request_file}"
        printf '{"enabled":false,"desired":{}}'
      BASH

      stdout, stderr, status = Open3.capture3(
        { "PATH" => "#{bin_dir}:#{host_path}" },
        "bash",
        script,
        "--env-file",
        env_file,
        "--once"
      )

      expect(status).to be_success, "expected success, got stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      request = File.read(request_file)
      expect(request).to include("https://syrus.example.test/api/v1/app/admin/macos_worker_update?")
      expect(request).to include("hostname=")
      expect(request).to include("worker_storage_key=storage-a")
    end
  end

  it "uses the scoped macOS worker token before the legacy API token" do
    Dir.mktmpdir do |raw_dir|
      dir = File.realpath(raw_dir)
      env_file = File.join(dir, "worker.env")
      request_file = File.join(dir, "request.txt")
      File.write(env_file, <<~ENV)
        SYRUS_APP_HOST=https://syrus.example.test/
        SYRUS_DATA_ROOT=#{dir}
        SYRUS_MACOS_WORKER_TOKEN=scoped-token
        SYRUS_API_TOKEN=legacy-admin-token
      ENV
      bin_dir = stub_prepare_commands(dir)
      write_executable(File.join(bin_dir, "curl"), <<~BASH)
        #!/usr/bin/env bash
        printf '%s\\n' "$*" > "#{request_file}"
        printf '{"enabled":false,"desired":{}}'
      BASH

      stdout, stderr, status = Open3.capture3(
        { "PATH" => "#{bin_dir}:#{host_path}" },
        "bash",
        script,
        "--env-file",
        env_file,
        "--once"
      )

      expect(status).to be_success, "expected success, got stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      request = File.read(request_file)
      expect(request).to include("Authorization: Bearer scoped-token")
      expect(request).not_to include("legacy-admin-token")
    end
  end

  it "downloads, verifies, activates, and prunes releases" do
    Dir.mktmpdir do |raw_dir|
      # macOS symlinks /var to /private/var, so mktmpdir hands back an
      # unresolved path while File.realpath (and the updater's own `pwd -P`)
      # report the resolved one. Resolve once here so every path derived below
      # is in the same namespace as what we compare it against.
      dir = File.realpath(raw_dir)
      install_root = File.join(dir, "install")
      releases_dir = File.join(install_root, "releases")
      current_link = File.join(install_root, "current")
      new_sha = "abc1234"
      FileUtils.mkdir_p(releases_dir)
      %w[old-a old-b old-c].each do |name|
        path = File.join(releases_dir, name)
        FileUtils.mkdir_p(path)
        File.write(File.join(path, "GIT_SHA"), "#{name}\n")
      end
      File.symlink(File.join(releases_dir, "old-a"), current_link)

      artifact = make_artifact(dir, sha: new_sha)
      metadata = File.join(dir, "metadata.json")
      env_file = File.join(dir, "worker.env")
      write_metadata(metadata, artifact: artifact, sha: new_sha, retention_count: 2)
      write_env(env_file, metadata: metadata)
      path = "#{stub_prepare_commands(dir)}:#{host_path}"

      stdout, stderr, status = Open3.capture3(
        {
          "PATH" => path,
          "SYRUS_MACOS_INSTALL_ROOT" => install_root,
          "SYRUS_MACOS_CURRENT_LINK" => current_link
        },
        "bash",
        script,
        "--env-file",
        env_file,
        "--once",
        "--skip-restart"
      )

      expect(status).to be_success, "expected success, got stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      expect(File.realpath(current_link)).to eq(File.join(releases_dir, new_sha))
      expect(File.read(File.join(current_link, "GIT_SHA")).strip).to eq(new_sha)
      expect(Dir.children(releases_dir)).to include(new_sha)
      expect(Dir.children(releases_dir).length).to eq(2)
    end
  end

  # Regression: a release whose bundle install failed was activated anyway --
  # run_once runs as an `if` condition, where bash ignores `set -e` -- and the
  # worker crash-looped on missing gems.
  it "stays on the current release and reports failure when preparing the new one fails" do
    Dir.mktmpdir do |raw_dir|
      dir = File.realpath(raw_dir)
      install_root = File.join(dir, "install")
      releases_dir = File.join(install_root, "releases")
      current_release = File.join(releases_dir, "aaa1111")
      current_link = File.join(install_root, "current")
      report_file = File.join(dir, "report.jsonl")
      bundle_log = File.join(dir, "bundle.log")
      FileUtils.mkdir_p(current_release)
      File.write(File.join(current_release, "GIT_SHA"), "aaa1111\n")
      File.symlink(current_release, current_link)

      artifact = make_artifact(dir, sha: "bbb2222")
      metadata = File.join(dir, "metadata.json")
      env_file = File.join(dir, "worker.env")
      write_metadata(metadata, artifact: artifact, sha: "bbb2222")
      write_env(env_file, metadata: metadata)
      File.open(env_file, "a") do |file|
        file.puts "SYRUS_UPDATE_REPORT_URL=https://syrus.example.test/report"
        file.puts "SYRUS_API_TOKEN=test-token"
      end
      bin_dir = stub_prepare_commands(dir)
      write_executable(File.join(bin_dir, "bundle"), <<~BASH)
        #!/usr/bin/env bash
        printf '%s\n' "$*" >> "#{bundle_log}"
        [[ "$1" == "install" ]] && { echo "An error occurred while installing mysql2" >&2; exit 5; }
        exit 0
      BASH
      write_executable(File.join(bin_dir, "curl"), <<~BASH)
        #!/usr/bin/env bash
        cat >> "#{report_file}"
        printf '\\n' >> "#{report_file}"
      BASH

      stdout, stderr, status = Open3.capture3(
        {
          "PATH" => "#{bin_dir}:#{host_path}",
          "SYRUS_MACOS_INSTALL_ROOT" => install_root,
          "SYRUS_MACOS_CURRENT_LINK" => current_link
        },
        "bash", script, "--env-file", env_file, "--once", "--skip-restart"
      )

      expect(status.exitstatus).to eq(1), "expected failure, got stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      expect(File.realpath(current_link)).to eq(current_release)
      expect(stdout).not_to include("activated")
      # A Homebrew build.mysql2 in the shared Bundler config would outrank
      # BUNDLE_BUILD__MYSQL2, so it is cleared before the install.
      expect(File.readlines(bundle_log, chomp: true).first(2))
        .to eq([ "config unset --local build.mysql2", "install --jobs 1" ])
      reports = File.readlines(report_file).map { |line| JSON.parse(line)["status"] }
      expect(reports.map { |report| report["state"] }).not_to include("restarting", "current")
      expect(reports).to include(a_hash_including("state" => "failed", "message" => "preparing release dependencies failed"))
    end
  end

  it "drops privileges for preparation and restores root ownership before installing the privileged updater" do
    Dir.mktmpdir do |raw_dir|
      dir = File.realpath(raw_dir)
      install_root = File.join(dir, "install")
      releases_dir = File.join(install_root, "releases")
      current_link = File.join(install_root, "current")
      current_release = File.join(releases_dir, "aaa1111")
      command_log = File.join(dir, "commands.log")
      privileged_updater = File.join(install_root, "libexec", "syrus-macos-updater")
      FileUtils.mkdir_p([ current_release, File.dirname(privileged_updater) ])
      File.write(File.join(current_release, "GIT_SHA"), "aaa1111\n")
      File.symlink(current_release, current_link)

      artifact = make_artifact(dir, sha: "bbb2222", command_log: command_log)
      metadata = File.join(dir, "metadata.json")
      env_file = File.join(dir, "worker.env")
      write_metadata(metadata, artifact: artifact, sha: "bbb2222")
      write_env(env_file, metadata: metadata)
      File.open(env_file, "a") do |file|
        file.puts "SYRUS_MACOS_SERVICE_USER=test-worker"
        file.puts "SYRUS_MACOS_PRIVILEGED_UPDATER_PATH=#{privileged_updater}"
      end

      bin_dir = stub_prepare_commands(dir)
      %w[bundle npm].each do |command|
        write_executable(File.join(bin_dir, command), <<~BASH)
          #!/usr/bin/env bash
          printf '#{command} %s BUNDLE_FROZEN=%s\n' "$PWD $*" "${BUNDLE_FROZEN:-}" >> #{command_log.inspect}
          printf '#{command} env ruby=%s node=%s bundle_path=%s\n' "$(command -v ruby)" "$(command -v node)" "${BUNDLE_PATH:-}" >> #{command_log.inspect}
        BASH
      end
      write_executable(File.join(bin_dir, "chown"), <<~BASH)
        #!/usr/bin/env bash
        printf 'chown %s\n' "$*" >> #{command_log.inspect}
      BASH
      write_executable(File.join(bin_dir, "sudo"), <<~BASH)
        #!/usr/bin/env bash
        printf 'sudo %s\n' "$*" >> #{command_log.inspect}
        while [[ "$1" == "-H" || "$1" == "-u" ]]; do
          if [[ "$1" == "-u" ]]; then shift 2; else shift; fi
        done
        exec "$@"
      BASH
      write_executable(File.join(bin_dir, "install"), <<~BASH)
        #!/usr/bin/env bash
        printf 'install %s\n' "$*" >> #{command_log.inspect}
        while [[ "$1" == -* ]]; do shift 2; done
        cp "$1" "$2"
        chmod 755 "$2"
      BASH

      stdout, stderr, status = Open3.capture3(
        {
          "PATH" => "#{bin_dir}:#{ENV.fetch('PATH')}",
          "SYRUS_MACOS_INSTALL_ROOT" => install_root,
          "SYRUS_MACOS_CURRENT_LINK" => current_link,
          "SYRUS_MACOS_UPDATE_TEST_ROOT" => "1"
        },
        "bash", script, "--env-file", env_file, "--once", "--skip-restart"
      )

      expect(status).to be_success, "stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      release_path = File.join(releases_dir, "bbb2222")
      commands = File.read(command_log)
      expect(commands).to include("sudo -H -u test-worker env")
      expect(commands).to include("bundle #{release_path}")
      expect(commands).to match(/^bundle .* BUNDLE_FROZEN=true$/)
      # The release's pinned Ruby is installed first and bundles into its own
      # per-version gem directory.
      # The release's pinned Ruby and Node are installed first, and bundling
      # runs on them, not on whatever the host's Homebrew provides.
      expect(File.read(File.join(dir, "mise-installs.log"))).to eq("ruby@#{pinned_ruby}\nnode@#{pinned_node}\n")
      expect(commands).to include(
        "bundle env ruby=#{dir}/rubies/#{pinned_ruby}/bin/ruby node=#{install_root}/nodes/#{pinned_node}/bin/node " \
        "bundle_path=#{install_root}/shared/bundles/ruby-#{pinned_ruby}-mysql-#{toolchain_pin("MYSQL_CLIENT_VERSION")}"
      )
      expect(commands).to include("install -o root -g wheel -m 644 #{release_path}/bin/macos-runtime-env #{File.dirname(privileged_updater)}/macos-runtime-env")
      expect(commands).to include("npm #{install_root}/shared/node/bbb2222")
      expect(commands).to include("check --env-file #{env_file}")
      expect(commands).to include("chown -R root:wheel #{release_path}")
      expect(commands).to include("install -o root -g wheel -m 755 #{release_path}/bin/syrus-macos-updater #{privileged_updater}")
      expect(File).to exist(privileged_updater)
      expect(File.stat(privileged_updater).mode & 0o777).to eq(0o755)
      expect(File.stat(release_path).mode & 0o022).to eq(0)
    end
  end

  # prune_releases decides what is stale by comparing each release directory
  # against the resolved target of the `current` symlink. `pwd -P` resolves
  # every symlink in a path, so if the install root is itself reached through
  # one, the release just activated did not match and was pruned as stale --
  # leaving `current` pointing at a directory that no longer existed, which
  # breaks the worker on its next start. A symlinked install path is ordinary
  # on macOS (/var and /tmp are both symlinks).
  it "keeps the activated release when the install root is reached through a symlink" do
    Dir.mktmpdir do |raw_dir|
      dir = File.realpath(raw_dir)
      real_root = File.join(dir, "real_install")
      install_root = File.join(dir, "install")
      FileUtils.mkdir_p(real_root)
      File.symlink(real_root, install_root)

      releases_dir = File.join(install_root, "releases")
      current_link = File.join(install_root, "current")
      new_sha = "abc1234"
      FileUtils.mkdir_p(releases_dir)
      %w[old-a old-b].each do |name|
        path = File.join(releases_dir, name)
        FileUtils.mkdir_p(path)
        File.write(File.join(path, "GIT_SHA"), "#{name}\n")
      end
      File.symlink(File.join(releases_dir, "old-a"), current_link)

      artifact = make_artifact(dir, sha: new_sha)
      metadata = File.join(dir, "metadata.json")
      env_file = File.join(dir, "worker.env")
      write_metadata(metadata, artifact: artifact, sha: new_sha, retention_count: 2)
      write_env(env_file, metadata: metadata)

      stdout, stderr, status = Open3.capture3(
        {
          "PATH" => "#{stub_prepare_commands(dir)}:#{host_path}",
          "SYRUS_MACOS_INSTALL_ROOT" => install_root,
          "SYRUS_MACOS_CURRENT_LINK" => current_link
        },
        "bash",
        script,
        "--env-file",
        env_file,
        "--once",
        "--skip-restart"
      )

      expect(status).to be_success, "expected success, got stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      expect(Dir.children(releases_dir)).to include(new_sha)
      expect(File.realpath(current_link)).to eq(File.join(real_root, "releases", new_sha))
    end
  end

  it "honors install path overrides from the worker env file" do
    Dir.mktmpdir do |raw_dir|
      # macOS symlinks /var to /private/var, so mktmpdir hands back an
      # unresolved path while File.realpath (and the updater's own `pwd -P`)
      # report the resolved one. Resolve once here so every path derived below
      # is in the same namespace as what we compare it against.
      dir = File.realpath(raw_dir)
      install_root = File.join(dir, "env-install")
      releases_dir = File.join(install_root, "releases")
      current_link = File.join(install_root, "current")
      new_sha = "def5678"
      FileUtils.mkdir_p(releases_dir)
      FileUtils.mkdir_p(File.join(releases_dir, "aaaaaaa"))
      File.write(File.join(releases_dir, "aaaaaaa", "GIT_SHA"), "aaaaaaa\n")
      File.symlink(File.join(releases_dir, "aaaaaaa"), current_link)

      artifact = make_artifact(dir, sha: new_sha)
      metadata = File.join(dir, "metadata.json")
      env_file = File.join(dir, "worker.env")
      write_metadata(metadata, artifact: artifact, sha: new_sha)
      write_env(env_file, metadata: metadata)
      File.open(env_file, "a") do |file|
        file.puts "SYRUS_MACOS_INSTALL_ROOT=#{install_root}"
      end
      path = "#{stub_prepare_commands(dir)}:#{host_path}"

      stdout, stderr, status = Open3.capture3(
        { "PATH" => path },
        "bash",
        script,
        "--env-file",
        env_file,
        "--once",
        "--skip-restart"
      )

      expect(status).to be_success, "expected success, got stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      expect(File.realpath(current_link)).to eq(File.join(releases_dir, new_sha))
      expect(File.read(File.join(current_link, "GIT_SHA")).strip).to eq(new_sha)
    end
  end

  # Regression: a release is prepared once, so a pinned tool the host lacked
  # (here the browser tools visual review needs) stayed missing for every
  # later poll while the updater kept reporting "already current".
  it "installs the current release's missing pinned tools instead of reporting it current" do
    Dir.mktmpdir do |raw_dir|
      dir = File.realpath(raw_dir)
      install_root = File.join(dir, "install")
      current_link = File.join(install_root, "current")
      FileUtils.mkdir_p(File.join(install_root, "releases"))
      sha = "abc1234"
      artifact = make_artifact(dir, sha: sha)
      metadata = File.join(dir, "metadata.json")
      env_file = File.join(dir, "worker.env")
      write_metadata(metadata, artifact: artifact, sha: sha)
      write_env(env_file, metadata: metadata)
      run = lambda do
        Open3.capture3(
          { "PATH" => "#{stub_prepare_commands(dir)}:#{host_path}",
            "SYRUS_MACOS_INSTALL_ROOT" => install_root, "SYRUS_MACOS_CURRENT_LINK" => current_link },
          "bash", script, "--env-file", env_file, "--once", "--skip-restart"
        )
      end

      stdout, stderr, status = run.call
      expect(status).to be_success, "expected the first install to succeed, got stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      stdout, stderr, status = run.call
      expect(status).to be_success, "expected an intact toolchain to stay current, got stderr=#{stderr.inspect}"
      expect(stdout).to include("already current at #{sha}")

      FileUtils.rm_rf(Dir[File.join(dir, "tools", "playwright", "*")])
      stdout, stderr, status = run.call

      expect(status).not_to be_success
      expect(stdout).not_to include("already current")
      expect(stderr).to include("the toolchain #{sha} pins is incomplete")
    end
  end

  # Regression: bash reads the updater once at start. Each release installs a
  # newer copy, but a production updater looped on a month-old copy that
  # never installed the browser tools, because nothing restarted it.
  it "restarts on the newly installed updater after a pass replaces it" do
    Dir.mktmpdir do |raw_dir|
      dir = File.realpath(raw_dir)
      install_root = File.join(dir, "install")
      current_release = File.join(install_root, "releases", "123abcd")
      current_link = File.join(install_root, "current")
      FileUtils.mkdir_p(current_release)
      File.write(File.join(current_release, "GIT_SHA"), "123abcd\n")
      File.symlink(current_release, current_link)
      libexec = File.join(dir, "libexec")
      FileUtils.mkdir_p(libexec)
      installed = File.join(libexec, "syrus-macos-updater")
      FileUtils.cp(script, installed)
      FileUtils.cp(File.join(root, "bin/macos-runtime-env"), File.join(libexec, "macos-runtime-env"))
      metadata = File.join(dir, "metadata.json")
      env_file = File.join(dir, "worker.env")
      write_metadata(metadata, artifact: make_artifact(dir, sha: "123abcd"), sha: "123abcd")
      write_env(env_file, metadata: metadata)

      Open3.popen2e(
        { "SYRUS_MACOS_INSTALL_ROOT" => install_root, "SYRUS_MACOS_CURRENT_LINK" => current_link,
          "POLL_INTERVAL_SECONDS" => "1" },
        "bash", installed, "--env-file", env_file
      ) do |_stdin, output, waiter|
        seen = +""
        Timeout.timeout(60, Timeout::Error, "updater never reported its current release") do
          seen << output.readline until seen.include?("already current")
        end
        replacement = "#{installed}.new"
        File.write(replacement, "#!/usr/bin/env bash\necho \"restarted with $*\"\n")
        File.rename(replacement, installed)

        finished = waiter.join(60)
        Process.kill("KILL", waiter.pid) unless finished
        seen << output.read.to_s
        expect(finished).to be_truthy, "the updater kept looping on its old code: #{seen}"
        expect(seen).to include("restarted with --env-file #{env_file}")
      rescue Timeout::Error
        Process.kill("KILL", waiter.pid) if waiter.alive?
        raise
      end
    end
  end

  it "skips activation when the current release already matches the desired sha" do
    Dir.mktmpdir do |raw_dir|
      # macOS symlinks /var to /private/var, so mktmpdir hands back an
      # unresolved path while File.realpath (and the updater's own `pwd -P`)
      # report the resolved one. Resolve once here so every path derived below
      # is in the same namespace as what we compare it against.
      dir = File.realpath(raw_dir)
      install_root = File.join(dir, "install")
      releases_dir = File.join(install_root, "releases")
      same_sha = "123abcd"
      current_release = File.join(releases_dir, same_sha)
      current_link = File.join(install_root, "current")
      FileUtils.mkdir_p(current_release)
      File.write(File.join(current_release, "GIT_SHA"), "#{same_sha}\n")
      File.symlink(current_release, current_link)

      artifact = make_artifact(dir, sha: same_sha)
      metadata = File.join(dir, "metadata.json")
      env_file = File.join(dir, "worker.env")
      write_metadata(metadata, artifact: artifact, sha: same_sha)
      write_env(env_file, metadata: metadata)

      stdout, stderr, status = Open3.capture3(
        { "SYRUS_MACOS_INSTALL_ROOT" => install_root, "SYRUS_MACOS_CURRENT_LINK" => current_link },
        "bash",
        script,
        "--env-file",
        env_file,
        "--once"
      )

      expect(status).to be_success, "expected success, got stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      expect(stdout).to include("already current at #{same_sha}")
      expect(File.realpath(current_link)).to eq(current_release)
    end
  end

  it "does not activate a desired release until the drain directive allows updating" do
    Dir.mktmpdir do |raw_dir|
      # macOS symlinks /var to /private/var, so mktmpdir hands back an
      # unresolved path while File.realpath (and the updater's own `pwd -P`)
      # report the resolved one. Resolve once here so every path derived below
      # is in the same namespace as what we compare it against.
      dir = File.realpath(raw_dir)
      install_root = File.join(dir, "install")
      releases_dir = File.join(install_root, "releases")
      current_release = File.join(releases_dir, "aaa1111")
      current_link = File.join(install_root, "current")
      FileUtils.mkdir_p(current_release)
      File.write(File.join(current_release, "GIT_SHA"), "aaa1111\n")
      File.symlink(current_release, current_link)

      artifact = make_artifact(dir, sha: "abc1234")
      metadata = File.join(dir, "metadata.json")
      env_file = File.join(dir, "worker.env")
      write_metadata(metadata, artifact: artifact, sha: "abc1234", drain: { state: "draining" })
      write_env(env_file, metadata: metadata)

      stdout, stderr, status = Open3.capture3(
        { "SYRUS_MACOS_INSTALL_ROOT" => install_root, "SYRUS_MACOS_CURRENT_LINK" => current_link },
        "bash",
        script,
        "--env-file",
        env_file,
        "--once",
        "--dry-run"
      )

      expect(status).to be_success, "expected success, got stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      expect(stdout).to include("no desired macOS worker release configured")
      expect(stdout).not_to include("would install abc1234")
      expect(File.realpath(current_link)).to eq(current_release)
    end
  end

  # Regression: Syrus sends a drain directive with every response, "none"
  # when no drain is in progress -- as for every release a deploy activates
  # -- and the updater read any state but "updating" as "hold off", so it
  # never installed a deploy's release.
  it "installs an enabled release when the drain directive says no drain is in progress" do
    Dir.mktmpdir do |raw_dir|
      dir = File.realpath(raw_dir)
      install_root = File.join(dir, "install")
      current_release = File.join(install_root, "releases", "aaa1111")
      current_link = File.join(install_root, "current")
      FileUtils.mkdir_p(current_release)
      File.write(File.join(current_release, "GIT_SHA"), "aaa1111\n")
      File.symlink(current_release, current_link)

      artifact = make_artifact(dir, sha: "abc1234")
      metadata = File.join(dir, "metadata.json")
      env_file = File.join(dir, "worker.env")
      write_metadata(metadata, artifact: artifact, sha: "abc1234", drain: { state: "none" })
      write_env(env_file, metadata: metadata)

      stdout, stderr, status = Open3.capture3(
        { "SYRUS_MACOS_INSTALL_ROOT" => install_root, "SYRUS_MACOS_CURRENT_LINK" => current_link },
        "bash", script, "--env-file", env_file, "--once", "--dry-run"
      )

      expect(status).to be_success, "stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      expect(stdout).to include("would install abc1234")
      expect(stdout).not_to include("no desired macOS worker release configured")
    end
  end

  it "reports a failed checksum without flipping the current symlink" do
    Dir.mktmpdir do |raw_dir|
      # macOS symlinks /var to /private/var, so mktmpdir hands back an
      # unresolved path while File.realpath (and the updater's own `pwd -P`)
      # report the resolved one. Resolve once here so every path derived below
      # is in the same namespace as what we compare it against.
      dir = File.realpath(raw_dir)
      install_root = File.join(dir, "install")
      releases_dir = File.join(install_root, "releases")
      current_release = File.join(releases_dir, "aaa1111")
      current_link = File.join(install_root, "current")
      report_file = File.join(dir, "report.jsonl")
      FileUtils.mkdir_p(current_release)
      File.write(File.join(current_release, "GIT_SHA"), "aaa1111\n")
      File.symlink(current_release, current_link)

      artifact = make_artifact(dir, sha: "bad2222")
      metadata = File.join(dir, "metadata.json")
      env_file = File.join(dir, "worker.env")
      write_metadata(metadata, artifact: artifact, sha: "bad2222", artifact_sha: "0" * 64)
      write_env(env_file, metadata: metadata)
      File.open(env_file, "a") do |file|
        file.puts "SYRUS_UPDATE_REPORT_URL=https://syrus.example.test/report"
        file.puts "SYRUS_API_TOKEN=test-token"
      end
      bin_dir = stub_prepare_commands(dir)
      write_executable(File.join(bin_dir, "curl"), <<~BASH)
        #!/usr/bin/env bash
        cat >> "#{report_file}"
        printf '\\n' >> "#{report_file}"
      BASH

      stdout, stderr, status = Open3.capture3(
        {
          "PATH" => "#{bin_dir}:#{host_path}",
          "SYRUS_MACOS_INSTALL_ROOT" => install_root,
          "SYRUS_MACOS_CURRENT_LINK" => current_link
        },
        "bash",
        script,
        "--env-file",
        env_file,
        "--once",
        "--skip-restart"
      )

      expect(status.exitstatus).to eq(1), "expected failure, got stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      expect(File.realpath(current_link)).to eq(current_release)
      reported_states = File.readlines(report_file).map { |line| JSON.parse(line).dig("status", "state") }
      expect(reported_states).to include("failed")
    end
  end

  # The worker drains in-flight runs for up to an hour after SIGTERM before
  # launchd restarts it on the new release, so the activation has to be
  # reported before the restart or a deploy waiting on it would wait that long.
  it "reports the activated release before restarting the worker" do
    Dir.mktmpdir do |raw_dir|
      dir = File.realpath(raw_dir)
      install_root = File.join(dir, "install")
      current_release = File.join(install_root, "releases", "aaa1111")
      current_link = File.join(install_root, "current")
      report_file = File.join(dir, "report.jsonl")
      FileUtils.mkdir_p(current_release)
      File.write(File.join(current_release, "GIT_SHA"), "aaa1111\n")
      File.symlink(current_release, current_link)

      artifact = make_artifact(dir, sha: "bbb2222")
      metadata = File.join(dir, "metadata.json")
      env_file = File.join(dir, "worker.env")
      write_metadata(metadata, artifact: artifact, sha: "bbb2222")
      write_env(env_file, metadata: metadata)
      File.open(env_file, "a") do |file|
        file.puts "SYRUS_UPDATE_REPORT_URL=https://syrus.example.test/report"
        file.puts "SYRUS_API_TOKEN=test-token"
      end
      bin_dir = stub_prepare_commands(dir)
      write_executable(File.join(bin_dir, "curl"), <<~BASH)
        #!/usr/bin/env bash
        cat >> "#{report_file}"
        printf '\\n' >> "#{report_file}"
      BASH

      stdout, stderr, status = Open3.capture3(
        { "PATH" => "#{bin_dir}:#{host_path}", "SYRUS_MACOS_INSTALL_ROOT" => install_root,
          "SYRUS_MACOS_CURRENT_LINK" => current_link },
        "bash", script, "--env-file", env_file, "--once", "--skip-restart"
      )

      expect(status).to be_success, "stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      reports = File.readlines(report_file).reject { |line| line.strip.empty? }.map { |line| JSON.parse(line).fetch("status") }
      states = reports.map { |report| report["state"] }
      restarting = reports.find { |report| report["state"] == "restarting" }
      expect(restarting).to include("current_version" => "bbb2222")
      expect(states.index("restarting")).to be < states.rindex("current")
    end
  end

  it "rejects target shas that could escape the releases directory" do
    Dir.mktmpdir do |raw_dir|
      # macOS symlinks /var to /private/var, so mktmpdir hands back an
      # unresolved path while File.realpath (and the updater's own `pwd -P`)
      # report the resolved one. Resolve once here so every path derived below
      # is in the same namespace as what we compare it against.
      dir = File.realpath(raw_dir)
      install_root = File.join(dir, "install")
      releases_dir = File.join(install_root, "releases")
      current_release = File.join(releases_dir, "aaa1111")
      current_link = File.join(install_root, "current")
      FileUtils.mkdir_p(current_release)
      File.write(File.join(current_release, "GIT_SHA"), "aaa1111\n")
      File.symlink(current_release, current_link)

      artifact = make_artifact(dir, sha: "fff9999")
      metadata = File.join(dir, "metadata.json")
      env_file = File.join(dir, "worker.env")
      write_metadata(metadata, artifact: artifact, sha: "../escape")
      write_env(env_file, metadata: metadata)

      stdout, stderr, status = Open3.capture3(
        { "SYRUS_MACOS_INSTALL_ROOT" => install_root },
        "bash",
        script,
        "--env-file",
        env_file,
        "--once",
        "--skip-restart"
      )

      expect(status.exitstatus).to eq(1), "expected failure, got stdout=#{stdout.inspect} stderr=#{stderr.inspect}"
      expect(stderr).to include("desired git_sha must be a 7-40 character hex git SHA")
      expect(File).not_to exist(File.join(install_root, "escape"))
      expect(File.realpath(current_link)).to eq(current_release)
    end
  end

  it "rejects an artifact whose detached signature does not match" do
    Dir.mktmpdir do |raw_dir|
      dir = File.realpath(raw_dir)
      install_root = File.join(dir, "install")
      releases_dir = File.join(install_root, "releases")
      current_release = File.join(releases_dir, "aaa1111")
      current_link = File.join(install_root, "current")
      FileUtils.mkdir_p(current_release)
      File.write(File.join(current_release, "GIT_SHA"), "aaa1111\n")
      File.symlink(current_release, current_link)

      artifact = make_artifact(dir, sha: "bbb2222")
      metadata = File.join(dir, "metadata.json")
      env_file = File.join(dir, "worker.env")
      write_metadata(metadata, artifact: artifact, sha: "bbb2222", artifact_signature: [ "not a signature" ].pack("m0"))
      write_env(env_file, metadata: metadata)

      _stdout, stderr, status = Open3.capture3(
        { "SYRUS_MACOS_INSTALL_ROOT" => install_root, "SYRUS_MACOS_CURRENT_LINK" => current_link },
        "bash", script, "--env-file", env_file, "--once", "--skip-restart"
      )

      expect(status).not_to be_success
      expect(stderr).to include("detached signature verification failed")
      expect(File.realpath(current_link)).to eq(current_release)
      expect(File).not_to exist(File.join(releases_dir, "bbb2222"))
    end
  end

  it "rejects non-HTTPS metadata URLs unless the test-only file transport is explicitly enabled" do
    Dir.mktmpdir do |dir|
      env_file = File.join(dir, "worker.env")
      File.write(env_file, "SYRUS_UPDATE_METADATA_URL=http://updates.example.test/metadata.json\n")

      _stdout, stderr, status = Open3.capture3("bash", script, "--env-file", env_file, "--once")

      expect(status).not_to be_success
      expect(stderr).to include("metadata URL must use https")
    end
  end
end
