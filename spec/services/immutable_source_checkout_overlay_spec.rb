require "rails_helper"
require "tmpdir"

RSpec.describe ImmutableSourceCheckoutOverlay, :ci_only do
  around do |example|
    Dir.mktmpdir("syrus-overlay") do |dir|
      @root = Pathname.new(dir)
      example.run
    end
  end

  let(:lower) { @root.join("lower").tap { |path| FileUtils.mkdir_p(path) } }
  let(:mount) { @root.join("mount") }

  def capture(success:, stdout: "", stderr: "", exit_status: success ? 0 : 32)
    result = ProcessRunner::Result.new(
      exit_status: exit_status, timed_out: false, stopped: false, silent_timed_out: false,
      operator_killed: false, aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )
    ProcessRunner::CaptureResult.new(
      result: result, stdout: stdout, stderr: stderr,
      stdout_truncated: false, stderr_truncated: false
    )
  end

  it "mounts overlayfs when the worker can mount it directly" do
    allow(described_class).to receive(:capability).and_return(described_class::Capability.new(:direct, nil))
    expect(described_class).to receive(:capture)
      .with(array_including("mount", /lowerdir=#{Regexp.escape(lower.to_s)}/), workdir: mount.dirname)
      .and_return(capture(success: true))

    result = described_class.mount(lower_path: lower, mount_path: mount)

    expect(result).to be_mounted
    expect(result.strategy).to eq("overlay")
    expect(result.lower_path).to eq(lower.to_s)
    expect(result.mount_path).to eq(mount.to_s)
    expect(mount).to be_directory
  end

  # The probe runs once per process, so a worker that cannot mount stops paying
  # for the attempt: production logged 2,232 failed mounts in one day before
  # this, each followed by the same fallback.
  it "does not attempt a mount on a worker that cannot do one" do
    allow(described_class).to receive(:capability)
      .and_return(described_class::Capability.new(:unavailable, "overlay mount failed: must be superuser to use mount"))
    expect(described_class).not_to receive(:capture)

    result = described_class.mount(lower_path: lower, mount_path: mount)

    expect(result).not_to be_mounted
    expect(result.strategy).to eq("copy")
    expect(result.reason).to eq("overlay mount failed: must be superuser to use mount")
  end

  it "returns the mount failure as the explicit fallback reason" do
    allow(described_class).to receive(:capability).and_return(described_class::Capability.new(:direct, nil))
    allow(described_class).to receive(:capture).and_return(capture(success: false, stderr: "wrong fs type"))

    result = described_class.mount(lower_path: lower, mount_path: mount)

    expect(result).not_to be_mounted
    expect(result.strategy).to eq("copy")
    expect(result.reason).to eq("overlay mount failed: wrong fs type")
  end

  describe ".probe_capability" do
    before do
      allow(RbConfig::CONFIG).to receive(:fetch).and_call_original
      allow(RbConfig::CONFIG).to receive(:fetch).with("host_os").and_return("linux-gnu")
      allow(File).to receive(:read).and_call_original
      allow(File).to receive(:read).with("/proc/filesystems").and_return("nodev\toverlay\n")
      allow(File).to receive(:read).with(%r{\A/proc/sys/}).and_raise(Errno::ENOENT)
      allow(File).to receive(:readlines).and_call_original
      allow(File).to receive(:readlines).with("/proc/self/status").and_return([])
      %w[mount unshare].each do |name|
        path = @root.join(name)
        path.write("#!/bin/sh\n")
        path.chmod(0o755)
      end
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with("PATH", any_args).and_return(@root.to_s)
    end

    it "reports a direct mount when the worker holds the capability" do
      allow(described_class).to receive(:capture).and_return(capture(success: true))

      capability = described_class.probe_capability

      expect(capability).to be_direct
      expect(capability).to be_available
    end

    # Kernels 5.11+ allow an unprivileged overlayfs mount inside a user
    # namespace, which is what a stock Kubernetes worker can actually do. The
    # strategy is used end to end: commands in the checkout run inside it.
    it "reports a user-namespace mount as available when only the unprivileged path works" do
      allow(described_class).to receive(:capture).and_return(
        capture(success: false, stderr: "must be superuser to use mount"),
        capture(success: true)
      )

      capability = described_class.probe_capability

      expect(capability).to be_user_namespace
      expect(capability).not_to be_direct
      expect(capability).to be_available
      expect(capability.reason).to include("must be superuser")
    end

    it "probes under the data-root scratch directory, not Dir.tmpdir, and cleans up" do
      probed = []
      allow(described_class).to receive(:capture) do |_command, workdir:|
        probed << workdir.to_s
        expect(workdir).to be_directory
        capture(success: true)
      end

      capability = described_class.probe_capability

      expect(capability).to be_direct
      expect(described_class.probe_root.to_s).to start_with(WorkflowWorkspace.data_root.to_s)
      expect(described_class.probe_root.to_s).to include("/#{WorkflowWorkspace::SCRATCH_DIR}/")
      expect(probed).to all(start_with("#{described_class.probe_root}/"))
      expect(capability.diagnostics["probe_dir"]).to start_with(described_class.probe_root.to_s)
      expect(probed.first).to eq(capability.diagnostics["probe_dir"])
      expect(Dir.children(described_class.probe_root)).to be_empty
    end

    it "unmounts and removes the probe directory even when the probe raises" do
      allow(described_class).to receive(:capture).and_raise(Errno::ENOSPC)

      capability = described_class.probe_capability

      expect(capability.strategy).to eq(:unavailable)
      expect(capability.reason).to include("overlay support probe failed")
      expect(Dir.children(described_class.probe_root)).to be_empty
    end

    it "reports neither when both paths are refused" do
      allow(described_class).to receive(:capture)
        .and_return(capture(success: false, stderr: "must be superuser to use mount"))

      capability = described_class.probe_capability

      expect(capability.strategy).to eq(:unavailable)
      expect(capability.reason).to include("direct mount denied (EPERM: must be superuser to use mount)")
      expect(capability.reason).to include("user-namespace mount denied")
    end

    it "records both attempts' command, exit status and trimmed stderr" do
      allow(described_class).to receive(:capture).and_return(
        capture(success: false, stderr: "direct boom", exit_status: 32),
        capture(success: false, stderr: "x" * 2000, exit_status: 1)
      )

      diagnostics = described_class.probe_capability.diagnostics

      expect(diagnostics.dig("direct", "command")).to start_with("mount -t overlay")
      expect(diagnostics.dig("direct", "exit_status")).to eq(32)
      expect(diagnostics.dig("direct", "stderr")).to eq("direct boom")
      expect(diagnostics.dig("user_namespace", "command")).to start_with("unshare --user")
      expect(diagnostics.dig("user_namespace", "exit_status")).to eq(1)
      expect(diagnostics.dig("user_namespace", "stderr").length).to be <= described_class::STDERR_LIMIT
    end

    context "when the environment explains the failure" do
      before do
        allow(described_class).to receive(:capture).and_return(capture(success: false, stderr: "Operation not permitted"))
      end

      it "names disabled user namespaces" do
        allow(File).to receive(:read).with("/proc/sys/user/max_user_namespaces").and_return("0")

        reason = described_class.probe_capability.reason

        expect(reason).to include("direct mount denied (EPERM: Operation not permitted)")
        expect(reason).to include("unprivileged user namespaces disabled (max_user_namespaces=0)")
      end

      it "names kernel.unprivileged_userns_clone" do
        allow(File).to receive(:read).with("/proc/sys/user/max_user_namespaces").and_return("1000")
        allow(File).to receive(:read).with("/proc/sys/kernel/unprivileged_userns_clone").and_return("0")

        expect(described_class.probe_capability.reason).to include("kernel.unprivileged_userns_clone=0")
      end

      it "names a missing unshare binary" do
        @root.join("unshare").delete

        capability = described_class.probe_capability

        expect(capability.reason).to include("unshare binary missing")
        expect(capability.diagnostics["unshare_available"]).to be(false)
      end

      it "names a missing mount binary" do
        @root.join("mount").delete

        expect(described_class.probe_capability.reason).to include("mount binary missing")
      end

      it "records environment facts" do
        allow(File).to receive(:readlines).with("/proc/self/status").and_return([ "CapEff:\t0000000000000000\n" ])

        diagnostics = described_class.probe_capability.diagnostics

        expect(diagnostics).to include("effective_uid" => Process.euid, "cap_sys_admin" => false, "overlay_in_proc_filesystems" => true)
        expect(diagnostics).to have_key("probe_dir_filesystem")
      end
    end

    it "explains an overlay-less kernel" do
      allow(File).to receive(:read).with("/proc/filesystems").and_return("nodev\ttmpfs\n")
      expect(described_class).not_to receive(:capture)

      capability = described_class.probe_capability

      expect(capability.strategy).to eq(:unavailable)
      expect(capability.reason).to include("not listed in /proc/filesystems")
      expect(capability.diagnostics["overlay_in_proc_filesystems"]).to be(false)
    end

    it "reports non-Linux workers without probing" do
      allow(RbConfig::CONFIG).to receive(:fetch).with("host_os").and_return("darwin")
      expect(described_class).not_to receive(:capture)

      expect(described_class.probe_capability.reason).to eq("overlayfs requires Linux workers")
    end
  end

  describe ".cap_sys_admin?" do
    it "reads bit 21 of CapEff" do
      allow(File).to receive(:readlines).and_call_original
      allow(File).to receive(:readlines).with("/proc/self/status").and_return([ "CapEff:\t0000000000200000\n" ])
      expect(described_class.cap_sys_admin?).to be(true)
      allow(File).to receive(:readlines).with("/proc/self/status").and_return([ "CapEff:\t0000000000000000\n" ])
      expect(described_class.cap_sys_admin?).to be(false)
    end
  end

  describe ".filesystem_type" do
    it "uses the longest matching mountpoint" do
      allow(File).to receive(:readlines).and_call_original
      allow(File).to receive(:readlines).with("/proc/self/mountinfo", chomp: true).and_return([
        "1 0 0:1 / / rw - ext4 /dev/sda rw",
        "2 1 0:2 / /data rw - overlay overlay rw"
      ])
      expect(described_class.filesystem_type("/data/x")).to eq("overlay")
      expect(described_class.filesystem_type("/other")).to eq("ext4")
    end
  end

  describe "user-namespace materialization" do
    let(:namespace) { described_class::Capability.new(:user_namespace, "direct mount denied", { "x" => 1 }) }

    before { allow(described_class).to receive(:capability).and_return(namespace) }

    it "prepares upper/work state and a marker instead of mounting on the host" do
      expect(described_class).not_to receive(:capture)

      result = described_class.mount(lower_path: lower, mount_path: mount)

      expect(result).to be_mounted
      expect(result).to be_user_namespace
      expect(result.mode).to eq(:user_namespace)
      expect(result.strategy).to eq("overlay")
      expect(Pathname.new(result.upper_path)).to be_directory
      expect(Pathname.new(result.work_path)).to be_directory
      expect(mount).to be_directory
      expect(described_class::NamespaceMount.marker_path_for(mount)).to be_file
    end

    it "builds the unshare wrapper with the overlay options" do
      described_class.mount(lower_path: lower, mount_path: mount)
      overlay = described_class::NamespaceMount.from_marker(described_class::NamespaceMount.marker_path_for(mount), mount)

      command = overlay.wrap([ "bundle", "exec", "rspec" ], chdir: mount.join("sub"))

      expect(command.first(8)).to eq(%w[unshare --user --map-root-user --mount --propagation unchanged sh -c])
      expect(command).to include(lower.realpath.to_s, mount.dirname.join(".mount.overlay", "upper").to_s,
        mount.dirname.join(".mount.overlay", "work").to_s)
      expect(command.last(3)).to eq(%w[bundle exec rspec])
      expect(command).to include(mount.to_s, mount.join("sub").to_s)
    end

    it "materializes a copy and disarms the wrapper when the namespace mount is refused" do
      checkout = @root.join("workflow-scratch", "1", "immutable-checkouts", "steps", "11")
      FileUtils.mkdir_p(lower.join("src"))
      File.write(lower.join("src", "complete.rb"), "complete")
      described_class.mount(lower_path: lower, mount_path: checkout)
      File.write(lower.join("input.txt"), "lower")
      File.write(checkout.join("input.txt"), "step input")
      overlay = described_class::NamespaceMount.for(checkout)
      fake_bin = @root.join("fake-bin")
      FileUtils.mkdir_p(fake_bin)
      File.write(fake_bin.join("mount"), "#!/bin/sh\nexit 32\n")
      FileUtils.chmod(0o755, fake_bin.join("mount"))

      argv = overlay.wrap([ "test", "-f", checkout.join("src", "complete.rb").to_s ], chdir: checkout)
      script_argv = argv.drop(6)
      env = { "PATH" => "#{fake_bin}:#{ENV.fetch('PATH')}" }

      expect(system(env, *script_argv)).to be(true)
      expect(checkout.join("src", "complete.rb").read).to eq("complete")
      expect(checkout.join("input.txt").read).to eq("step input")
      expect(described_class::NamespaceMount.for(checkout)).to be_nil
    end

    it "keeps a disappeared lower directory as a structured namespace failure" do
      checkout = @root.join("workflow-scratch", "1", "immutable-checkouts", "steps", "12")
      described_class.mount(lower_path: lower, mount_path: checkout)
      FileUtils.rm_rf(lower)

      overlay = described_class::NamespaceMount.for(checkout)

      expect(overlay).to be_present
      expect(overlay.lower_path).to eq(lower.to_s)
    end

    it "lets concurrent graders copy-fallback from the same immutable lower tree" do
      FileUtils.mkdir_p(lower.join("src"))
      File.write(lower.join("src", "complete.rb"), "complete")
      fake_bin = @root.join("concurrent-fake-bin")
      FileUtils.mkdir_p(fake_bin)
      File.write(fake_bin.join("mount"), "#!/bin/sh\nexit 32\n")
      FileUtils.chmod(0o755, fake_bin.join("mount"))
      env = { "PATH" => "#{fake_bin}:#{ENV.fetch('PATH')}" }

      results = 12.times.map do |index|
        Thread.new do
          checkout = @root.join("workflow-scratch", "1", "immutable-checkouts", "steps", (100 + index).to_s)
          described_class.mount(lower_path: lower, mount_path: checkout)
          overlay = described_class::NamespaceMount.for(checkout)
          argv = overlay.wrap([ "test", "-f", checkout.join("src", "complete.rb").to_s ], chdir: checkout)
          system(env, *argv.drop(6)) && described_class::NamespaceMount.for(checkout).nil?
        end
      end.map(&:value)

      expect(results).to all(be(true))
    end

    it "ignores forged upper, work and mount paths in a marker the graded command rewrote" do
      mount = @root.join("workflow-scratch", "1", "immutable-checkouts", "steps", "9")
      described_class.mount(lower_path: lower, mount_path: mount)
      victim = @root.join("victim")
      FileUtils.mkdir_p(victim)
      marker = described_class::NamespaceMount.marker_path_for(mount)
      payload = JSON.parse(marker.read).merge(
        "upper_path" => victim.to_s, "work_path" => victim.to_s, "mount_path" => victim.to_s
      )
      marker.write(JSON.generate(payload))

      overlay = described_class::NamespaceMount.for(mount)

      expect(overlay.mount_path).to eq(mount.to_s)
      expect(overlay.upper_path).to eq(mount.dirname.join(".9.overlay", "upper").to_s)
      expect(overlay.options).not_to include(victim.to_s)
    end

    it "rejects a forged lower path instead of copying worker files on mount fallback" do
      mount = @root.join("workflow-scratch", "1", "immutable-checkouts", "steps", "10")
      described_class.mount(lower_path: lower, mount_path: mount)
      victim = @root.join("victim").tap { |path| FileUtils.mkdir_p(path) }
      File.write(victim.join("secret"), "worker secret")
      marker = described_class::NamespaceMount.marker_path_for(mount)
      forged = Rails.application.message_verifier(:attacker_controlled).generate(victim.to_s)
      marker.write(JSON.generate("signed_lower_path" => forged))

      expect(described_class::NamespaceMount.for(mount)).to be_nil
      expect(mount.join("secret")).not_to exist
    end

    it "rejects a signed lower path replaced by a symlink before mounting or copying" do
      checkout = @root.join("workflow-scratch", "1", "immutable-checkouts", "steps", "13")
      File.write(lower.join("expected"), "prepared source")
      described_class.mount(lower_path: lower, mount_path: checkout)
      overlay = described_class::NamespaceMount.for(checkout)
      original = @root.join("moved-lower")
      FileUtils.mv(lower, original)
      victim = @root.join("victim").tap { |path| FileUtils.mkdir_p(path) }
      File.write(victim.join("secret"), "worker secret")
      File.symlink(victim, lower)
      fake_bin = @root.join("symlink-fake-bin")
      FileUtils.mkdir_p(fake_bin)
      File.write(fake_bin.join("mount"), "#!/bin/sh\nexit 32\n")
      FileUtils.chmod(0o755, fake_bin.join("mount"))

      argv = overlay.wrap([ "true" ], chdir: checkout)
      script_argv = argv.drop(6)
      env = { "PATH" => "#{fake_bin}:#{ENV.fetch('PATH')}" }

      expect(system(env, *script_argv)).to be(false)
      expect(checkout.join("secret")).not_to exist
      expect(checkout.join("expected")).not_to exist
    end

    it "exports what a command wrote to the upperdir onto the host mount directory, keeping inputs" do
      mount = @root.join("workflow-scratch", "1", "immutable-checkouts", "steps", "7")
      result = described_class.mount(lower_path: lower, mount_path: mount)
      File.write(mount.join("input.txt"), "profile")
      upper = Pathname.new(result.upper_path)
      FileUtils.mkdir_p(upper.join("coverage"))
      File.write(upper.join("coverage", "lcov.info"), "TN:")
      File.symlink("lcov.info", upper.join("coverage", "link"))

      overlay = described_class::NamespaceMount.for(mount)
      expect(overlay.export_outputs!).to eq(2)

      expect(mount.join("coverage", "lcov.info").read).to eq("TN:")
      expect(mount.join("coverage", "link")).to be_symlink
      expect(mount.join("input.txt").read).to eq("profile")
    end

    it "refuses an exported symlink to a sibling path with the mount prefix" do
      mount = @root.join("workflow-scratch", "1", "immutable-checkouts", "steps", "7")
      result = described_class.mount(lower_path: lower, mount_path: mount)
      sibling = Pathname.new("#{mount}-evil").tap { |path| FileUtils.mkdir_p(path) }
      upper = Pathname.new(result.upper_path)
      File.symlink(sibling, upper.join("escaped"))

      overlay = described_class::NamespaceMount.for(mount)

      expect(overlay.export_outputs!).to eq(0)
      expect(mount.join("escaped")).not_to exist
    end

    it "refuses an exported absolute symlink outside the mount" do
      mount = @root.join("workflow-scratch", "1", "immutable-checkouts", "steps", "7")
      result = described_class.mount(lower_path: lower, mount_path: mount)
      outside = @root.join("outside").tap { |path| FileUtils.mkdir_p(path) }
      upper = Pathname.new(result.upper_path)
      File.symlink(outside, upper.join("escaped"))

      overlay = described_class::NamespaceMount.for(mount)

      expect(overlay.export_outputs!).to eq(0)
      expect(mount.join("escaped")).not_to exist
    end

    it "keeps an exported relative symlink whose target is inside the mount" do
      mount = @root.join("workflow-scratch", "1", "immutable-checkouts", "steps", "7")
      result = described_class.mount(lower_path: lower, mount_path: mount)
      upper = Pathname.new(result.upper_path)
      FileUtils.mkdir_p(upper.join("coverage"))
      File.write(upper.join("coverage", "lcov.info"), "TN:")
      File.symlink("lcov.info", upper.join("coverage", "latest"))

      overlay = described_class::NamespaceMount.for(mount)

      expect(overlay.export_outputs!).to eq(2)
      expect(mount.join("coverage", "latest")).to be_symlink
      expect(mount.join("coverage", "latest").readlink.to_s).to eq("lcov.info")
    end

    def capture_request(runner)
      allow(ProcessRunner.backend).to receive(:run) { |request| request }
      runner.run
    end

    it "exports after a ProcessRunner command finishes" do
      checkout = @root.join("workflow-scratch", "1", "immutable-checkouts", "steps", "8")
      result = described_class.mount(lower_path: lower, mount_path: checkout)
      File.write(Pathname.new(result.upper_path).join("out.xml"), "<x/>")
      runner = ProcessRunner.new(
        env: {}, command: [ "true" ], mounts: ProcessRunner.mounts(checkout), network: "grader", timeout: 5
      )
      capture_request(runner)

      expect(checkout.join("out.xml").read).to eq("<x/>")
    end

    it "wraps commands run in the checkout through ProcessRunner, starting at the mount point" do
      checkout = @root.join("workflow-scratch", "1", "immutable-checkouts", "steps", "9")
      described_class.mount(lower_path: lower, mount_path: checkout)

      runner = ProcessRunner.new(
        env: {}, command: [ "echo", "hi" ], mounts: ProcessRunner.mounts(checkout.join("sub")),
        network: "grader", timeout: 5
      )
      request = capture_request(runner)

      expect(request.command.first(2)).to eq(%w[unshare --user])
      expect(request.command.last(2)).to eq(%w[echo hi])
      expect(request.chdir).to eq(checkout.to_s)
    end

    it "leaves commands outside a namespace checkout alone" do
      runner = ProcessRunner.new(
        env: {}, command: [ "echo", "hi" ], mounts: ProcessRunner.mounts(@root), network: "grader", timeout: 5
      )
      request = capture_request(runner)

      expect(request.command).to eq(%w[echo hi])
      expect(request.chdir).to eq(@root.to_s)
    end

    it "falls back, with the reason, when a path cannot be expressed as mount options" do
      result = described_class.mount(lower_path: lower, mount_path: @root.join("a,b"))

      expect(result).not_to be_mounted
      expect(result.reason).to include("commas, colons or whitespace")
    end

    it "frees upper/work state and disarms the wrapper on release, keeping the mount directory" do
      checkout = @root.join("workflow-scratch", "1", "immutable-checkouts", "steps", "9")
      result = described_class.mount(lower_path: lower, mount_path: checkout)
      File.write(File.join(result.upper_path, "big"), "x")
      File.write(checkout.join("grade.log"), "log")

      expect(described_class.release_namespace_state!(checkout)).to be(true)

      expect(Pathname.new(result.upper_path)).not_to exist
      expect(Pathname.new(result.work_path)).not_to exist
      expect(described_class::NamespaceMount.for(checkout)).to be_nil
      expect(checkout.join("grade.log").read).to eq("log")
      expect(described_class.release_namespace_state!(checkout)).to be(false)
    end
  end

  it "reports a mounted overlay's mode" do
    expect(described_class::Result.new(true, nil, "l", "u", "w", "m").mode).to eq(:direct)
    expect(described_class::Result.new(false, "no", "l", "u", "w", "m").mode).to be_nil
  end

  it "serializes a capability with its diagnostics" do
    capability = described_class::Capability.new(:unavailable, "nope", { "a" => 1 })
    expect(capability.to_h).to eq("strategy" => "unavailable", "reason" => "nope", "diagnostics" => { "a" => 1 })
  end
end
