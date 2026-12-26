require "rbconfig"
require "tmpdir"
require "find"
require "fileutils"

class ImmutableSourceCheckoutOverlay
  # `mode` says how a mounted overlay exists: :direct (a real mount in the
  # worker's own mount namespace) or :user_namespace (no host mount at all; the
  # overlay is mounted by a wrapper around each command that runs in the
  # workspace, see NamespaceMount). Unmounted results have no mode.
  Result = Data.define(:mounted, :reason, :lower_path, :upper_path, :work_path, :mount_path, :mode) do
    def initialize(mounted:, reason:, lower_path:, upper_path:, work_path:, mount_path:, mode: nil)
      super(mounted: mounted, reason: reason, lower_path: lower_path, upper_path: upper_path,
            work_path: work_path, mount_path: mount_path, mode: mounted ? (mode || :direct) : nil)
    end

    def mounted? = mounted

    def user_namespace? = mode == :user_namespace

    def strategy = mounted ? "overlay" : "copy"

    # Recorded as `overlay_mode` so a step says which mount strategy ran.
    def to_h
      super.merge(mode: mode&.to_s).compact
    end
  end

  # An overlay that exists only inside a user and mount namespace. Nothing is
  # mounted on the host: the host path is an empty directory, and every
  # command run with a working directory inside it (ProcessRunner asks
  # NamespaceMount.for) is wrapped so that it first mounts the overlay in a
  # fresh namespace and then execs the command there as the mapped user. The
  # namespace, and with it the mount, vanishes when the command exits; the
  # only state is the upperdir and workdir beside the mount path, which
  # .release_namespace_state! removes when the step finishes.
  #
  # The wrapper is described by a marker file next to the upper/work
  # directories, so a command spawned from any process finds it without shared
  # memory, and deleting that state also disarms the wrapper.
  NamespaceMount = Data.define(:lower_path, :upper_path, :work_path, :mount_path) do
    MARKER = "namespace.json".freeze
    VERIFIER_PURPOSE = :immutable_source_checkout_overlay_lower_path
    CHECKOUT_MARKER_SEGMENT = "/immutable-checkouts/steps/".freeze
    MAX_DEPTH = 12
    # If a worker admitted user-namespace overlays but this particular mount
    # is refused, materialize the immutable lower tree into the step directory
    # and disarm the marker before running the command. The fallback is chosen
    # from mount's exit status, never from its prose output. Exit 126 means
    # neither strategy could establish a workspace.
    SCRIPT = "lower=$1; upper=$2; work=$3; state=$4; mnt=$5; dir=$6; shift 6; " \
             'cd -P -- "$lower" || exit 126; test "$(pwd -P)" = "$lower" || exit 126; ' \
             'opts="lowerdir=$mnt:/proc/self/cwd,upperdir=$upper,workdir=$work"; ' \
             'mount -t overlay overlay -o "$opts" "$mnt" || { ' \
             'cp -an . "$mnt"/ && rm -rf "$state" || exit 126; }; ' \
             'cd "$dir" || exit 126; exec "$@"'.freeze

    def self.marker_path_for(mount_path)
      mount_path = Pathname.new(mount_path)
      mount_path.dirname.join(".#{mount_path.basename}.overlay", MARKER)
    end

    # The namespace mount whose tree contains +path+, or nil.
    def self.for(path)
      candidate = Pathname.new(path.to_s).expand_path
      return nil unless "#{candidate}/".include?(CHECKOUT_MARKER_SEGMENT)

      MAX_DEPTH.times do
        marker = marker_path_for(candidate)
        return from_marker(marker, candidate) if marker.file?

        parent = candidate.dirname
        return nil if parent == candidate || !"#{parent}/".include?(CHECKOUT_MARKER_SEGMENT)

        candidate = parent
      end
      nil
    rescue SystemCallError, JSON::ParserError
      nil
    end

    # The marker sits where the graded command can write, so nothing in it is
    # trusted for the paths the host acts on: the mount point is validated,
    # the upper/work directories are derived from it, and the lower path is
    # authenticated with a token bound to this mount point. The lower directory
    # may have disappeared so the wrapper can return the structured workspace
    # failure instead of silently running in the empty mount point. A marker
    # that fails any check is
    # treated as absent (the command then runs unwrapped, in the empty mount
    # point, and fails rather than touching anything else).
    def self.from_marker(marker, mount_path)
      mount_path = Pathname.new(mount_path.to_s)
      root = mount_path.dirname.join(".#{mount_path.basename}.overlay")
      payload = JSON.parse(marker.read)
      lower = verifier.verify(payload["signed_lower_path"], purpose: verifier_purpose(mount_path)).to_s
      return nil unless safe_path?(lower) && safe_dir?(mount_path.to_s)

      new(lower_path: lower, upper_path: root.join("upper").to_s,
          work_path: root.join("work").to_s, mount_path: mount_path.to_s)
    rescue ActiveSupport::MessageVerifier::InvalidSignature, TypeError
      nil
    end

    def self.verifier = Rails.application.message_verifier(VERIFIER_PURPOSE)

    def self.verifier_purpose(mount_path) = "lower-path:#{Pathname.new(mount_path.to_s).expand_path}"

    def self.safe_dir?(path)
      safe_path?(path) && Pathname.new(path).directory? && !Pathname.new(path).symlink?
    end

    def self.safe_path?(path)
      pn = Pathname.new(path)
      pn.absolute? && !path.match?(/[,\s\0]/) && !path.include?(":") && pn.cleanpath.to_s == path
    end

    def write_marker!
      marker = self.class.marker_path_for(mount_path)
      FileUtils.mkdir_p(marker.dirname)
      signed_lower_path = self.class.verifier.generate(
        lower_path.to_s,
        purpose: self.class.verifier_purpose(mount_path)
      )
      marker.write(JSON.generate("signed_lower_path" => signed_lower_path))
    end

    # The host-side mount directory is layered on top of the lower tree, so
    # files written there before a command runs (grader inputs, runtime
    # profiles) are visible inside the namespace.
    def options = "lowerdir=#{mount_path}:#{lower_path},upperdir=#{upper_path},workdir=#{work_path}"

    # Makes what a command wrote visible on the host. The overlay is gone once
    # the command's namespace exits, but host-side readers (coverage and test
    # output collection) look at the mount directory, so each file in the
    # upperdir is hardlinked (copied across filesystems) into it. Whiteouts
    # (deletions) are not propagated, and the untouched lower tree is not
    # mirrored: the host sees only inputs and outputs, never the whole tree.
    def export_outputs!
      upper = Pathname.new(upper_path)
      mount = Pathname.new(mount_path)
      return 0 unless upper.directory? && !upper.symlink? && !mount.symlink?

      mount_root = mount.realpath

      count = 0
      Find.find(upper.to_s) do |entry|
        next if entry == upper.to_s

        stat = File.lstat(entry)
        dest = mount.join(Pathname.new(entry).relative_path_from(upper))
        next if dest.dirname.exist? && !contained_path?(dest.dirname.realpath, mount_root)
        if stat.directory?
          FileUtils.mkdir_p(dest)
        elsif stat.symlink?
          next unless exported_symlink_contained?(File.readlink(entry), dest, mount_root)

          FileUtils.rm_f(dest)
          File.symlink(File.readlink(entry), dest)
          count += 1
        elsif stat.file?
          FileUtils.mkdir_p(dest.dirname)
          FileUtils.rm_f(dest)
          begin
            File.link(entry, dest)
          rescue SystemCallError
            FileUtils.cp(entry, dest)
          end
          count += 1
        end
      end
      count
    end

    def contained_path?(path, root)
      path = path.to_s
      root = root.to_s
      path == root || path.start_with?("#{root}/")
    end

    def exported_symlink_contained?(target, dest, mount_root)
      target_path = Pathname.new(target)
      target_path = dest.dirname.join(target_path) unless target_path.absolute?
      contained_path?(resolved_path(target_path), mount_root)
    end

    # Resolve every existing component so a target cannot escape through an
    # input symlink. A dangling target is checked from its deepest existing
    # ancestor, preserving safe links to outputs exported later in the walk.
    def resolved_path(path)
      missing = []
      cursor = path.expand_path
      until cursor.exist? || cursor.symlink?
        missing.unshift(cursor.basename)
        parent = cursor.dirname
        return cursor if parent == cursor

        cursor = parent
      end
      missing.reduce(cursor.realpath) { |resolved, segment| resolved.join(segment) }.cleanpath
    rescue Errno::ENOENT, Errno::ELOOP
      nil
    end

    # The command that runs +command+ inside the overlay, as an argv. It must
    # be spawned with +mount_path+ as its working directory (the only part of
    # the tree that exists on the host); +chdir+ is where the command itself
    # should start inside the overlay.
    def wrap(command, chdir:)
      [
        "unshare", "--user", "--map-root-user", "--mount", "--propagation", "unchanged",
        "sh", "-c", SCRIPT, "syrus-overlay", lower_path.to_s, upper_path.to_s, work_path.to_s,
        self.class.marker_path_for(mount_path).dirname.to_s, mount_path.to_s, chdir.to_s, *command
      ]
    end
  end

  # What this worker can actually do, probed once per process.
  #
  # The support check used to be "Linux, and overlay is in /proc/filesystems",
  # which cannot see the thing that actually stops the mount: an unprivileged
  # container has no effective CAP_SYS_ADMIN, so `mount` is refused with
  # "must be superuser to use mount". On a stock Kubernetes worker that made
  # every single materialization attempt a failed mount plus a misleading log
  # line -- 2,232 of them in one production day -- before falling back.
  #
  # The probe also records whether a mount inside a user namespace would work
  # (kernels 5.11+ allow unprivileged overlayfs there; `unshare` needs
  # --propagation unchanged, since remounting / private is itself privileged).
  # That strategy is used end to end (see NamespaceMount): the mount lives in
  # the namespace, so ProcessRunner wraps every command run in the checkout.
  #
  # The probe runs under the data root's scratch directory, where real
  # checkouts live, not under /tmp: on a worker whose root filesystem is
  # itself overlayfs, an overlay whose upper/work dirs are on overlayfs fails
  # with EINVAL ("wrong fs type"), which made the probe report "user
  # namespace unavailable" for hosts where the real mount would work.
  #
  # `diagnostics` is a bounded, string-keyed hash explaining the outcome: the
  # command, exit status and trimmed stderr of both mount attempts plus the
  # environment facts that decide them (see .environment_diagnostics). It is
  # recorded on fallback Steps and in worker health so a fallback can be
  # explained without reading logs.
  Capability = Data.define(:strategy, :reason, :diagnostics) do
    def initialize(strategy:, reason:, diagnostics: {})
      super
    end

    def direct? = strategy == :direct

    def user_namespace? = strategy == :user_namespace

    # A user-namespace mount is real, but only for commands wrapped in the
    # namespace (see NamespaceMount), which the workspace arranges.
    def available? = direct? || user_namespace?

    def to_h
      { "strategy" => strategy.to_s, "reason" => reason, "diagnostics" => diagnostics }
    end
  end

  STDERR_LIMIT = 500
  COMMAND_LIMIT = 300
  CAP_SYS_ADMIN_BIT = 21
  PERMISSION_DENIED = /operation not permitted|must be superuser|permission denied|EPERM|EACCES/i

  def self.capability(refresh: false)
    @capability = nil if refresh
    @capability ||= probe_capability
  end

  def self.probe_capability
    diagnostics = environment_diagnostics
    return build_capability(:unavailable, "overlayfs requires Linux workers", diagnostics) unless RbConfig::CONFIG.fetch("host_os").match?(/linux/i)
    unless overlay_filesystem_available?
      diagnostics["overlay_in_proc_filesystems"] = false
      return build_capability(:unavailable, "overlayfs is not listed in /proc/filesystems (kernel without overlay support)", diagnostics)
    end
    diagnostics["overlay_in_proc_filesystems"] = true

    FileUtils.mkdir_p(probe_root)
    Dir.mktmpdir("syrus-overlay-probe-", probe_root.to_s) do |dir|
      probe = Pathname.new(dir)
      diagnostics["probe_dir_filesystem"] = filesystem_type(probe)
      diagnostics["probe_dir"] = probe.to_s
      %w[lower upper work mount].each { |name| FileUtils.mkdir_p(probe.join(name)) }
      options = "lowerdir=#{probe.join('lower')},upperdir=#{probe.join('upper')},workdir=#{probe.join('work')}"
      mount_point = probe.join("mount").to_s

      direct_command = [ "mount", "-t", "overlay", "overlay", "-o", options, mount_point ]
      direct = capture(direct_command, workdir: probe)
      diagnostics["direct"] = attempt_diagnostics(direct_command, direct)
      if direct.success?
        unmount(mount_point)
        next build_capability(:direct, nil, diagnostics)
      end
      unmount(mount_point) if mountpoints_under(probe).any?

      namespace_command = [
        "unshare", "--user", "--map-root-user", "--mount", "--propagation", "unchanged",
        "sh", "-c", "mount -t overlay overlay -o #{options} #{mount_point}"
      ]
      namespace = capture(namespace_command, workdir: probe)
      diagnostics["user_namespace"] = attempt_diagnostics(namespace_command, namespace)
      reason = failure_reason(diagnostics, namespace_succeeded: namespace.success?)
      next build_capability(:user_namespace, reason, diagnostics) if namespace.success?

      build_capability(:unavailable, reason, diagnostics)
    end
  rescue StandardError => e
    build_capability(:unavailable, "overlay support probe failed: #{e.class}: #{e.message}", diagnostics || {})
  end

  # Beside the per-workflow scratch directories, so the probe sees the same
  # filesystem as a real checkout.
  def self.probe_root
    WorkflowWorkspace.data_root.join(WorkflowWorkspace::SCRATCH_DIR, ".overlay-probes")
  end

  def self.build_capability(strategy, reason, diagnostics)
    Capability.new(strategy: strategy, reason: reason, diagnostics: diagnostics)
  end

  def self.attempt_diagnostics(command, capture)
    {
      "command" => command.join(" ").truncate(COMMAND_LIMIT),
      "exit_status" => capture.result.exit_status,
      "stderr" => capture.stderr.to_s.strip.truncate(STDERR_LIMIT)
    }
  end

  # Names the actual blocking cause, e.g. "direct mount denied (EPERM: must be
  # superuser to use mount) and user-namespace mount denied: unprivileged user
  # namespaces disabled (max_user_namespaces=0)".
  def self.failure_reason(diagnostics, namespace_succeeded:)
    direct = describe_attempt("direct mount", diagnostics.fetch("direct"))
    if namespace_succeeded
      return "overlay mount failed: #{direct}; user-namespace mount works"
    end

    namespace = describe_attempt("user-namespace mount", diagnostics.fetch("user_namespace"))
    cause = namespace_blocker(diagnostics)
    "overlay mount failed: #{direct} and #{namespace}#{cause ? ": #{cause}" : ""}"
  end

  def self.describe_attempt(label, attempt)
    stderr = attempt["stderr"].presence
    detail = stderr || "exit #{attempt['exit_status']}"
    if stderr&.match?(PERMISSION_DENIED)
      "#{label} denied (EPERM: #{detail})"
    else
      "#{label} failed (#{detail})"
    end
  end

  def self.namespace_blocker(diagnostics)
    return "unshare binary missing" if diagnostics["unshare_available"] == false
    return "mount binary missing" if diagnostics["mount_available"] == false
    return "unprivileged user namespaces disabled (max_user_namespaces=0)" if diagnostics["max_user_namespaces"] == 0
    return "unprivileged user namespaces disabled (kernel.unprivileged_userns_clone=0)" if diagnostics["unprivileged_userns_clone"] == 0
    return "unprivileged user namespaces restricted (apparmor_restrict_unprivileged_userns=1)" if diagnostics["apparmor_restrict_unprivileged_userns"] == 1
    return "no CAP_SYS_ADMIN and user namespace unavailable (seccomp/AppArmor profile or nested overlayfs on #{diagnostics['probe_dir_filesystem'] || 'unknown'} suspected)" if diagnostics["cap_sys_admin"] == false

    nil
  end

  # Environment facts that decide whether a mount can work. Every value is a
  # scalar, read best-effort; nothing here is sensitive.
  def self.environment_diagnostics
    {
      "effective_uid" => Process.euid,
      "cap_sys_admin" => cap_sys_admin?,
      "max_user_namespaces" => read_integer("/proc/sys/user/max_user_namespaces"),
      "unprivileged_userns_clone" => read_integer("/proc/sys/kernel/unprivileged_userns_clone"),
      "apparmor_restrict_unprivileged_userns" => read_integer("/proc/sys/kernel/apparmor_restrict_unprivileged_userns"),
      "mount_available" => executable_on_path?("mount"),
      "unshare_available" => executable_on_path?("unshare"),
      "workspace_root_filesystem" => workspace_root_filesystem
    }.compact
  end

  def self.workspace_root_filesystem
    filesystem_type(WorkflowWorkspace.data_root)
  rescue StandardError
    nil
  end

  def self.cap_sys_admin?
    line = File.readlines("/proc/self/status").find { |l| l.start_with?("CapEff:") }
    return nil unless line

    line.split.last.to_i(16)[CAP_SYS_ADMIN_BIT] == 1
  rescue SystemCallError
    nil
  end

  def self.read_integer(path)
    Integer(File.read(path).strip, 10)
  rescue SystemCallError, ArgumentError
    nil
  end

  def self.executable_on_path?(name)
    ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).any? do |dir|
      candidate = File.join(dir, name)
      File.file?(candidate) && File.executable?(candidate)
    end
  end

  # Filesystem type of the mount containing `path`: the longest mountpoint
  # prefix in /proc/self/mountinfo.
  def self.filesystem_type(path)
    target = Pathname.new(path).expand_path.to_s
    best = nil
    File.readlines("/proc/self/mountinfo", chomp: true).each do |line|
      head, tail = line.split(" - ", 2)
      next unless tail

      mountpoint = head.split[4].to_s.gsub("\\040", " ")
      next unless target == mountpoint || target.start_with?(mountpoint.chomp("/") + "/")

      best = [ mountpoint, tail.split.first ] if best.nil? || mountpoint.length > best[0].length
    end
    best&.last
  rescue SystemCallError
    nil
  end

  def self.overlay_filesystem_available?
    File.read("/proc/filesystems").lines.any? { |line| line.split.last == "overlay" }
  rescue Errno::ENOENT, Errno::EACCES
    false
  end

  def self.capture(command, workdir:)
    ProcessRunner.new(
      env: {}, command: command, mounts: ProcessRunner.mounts(workdir),
      network: "grader", timeout: 2.minutes, kind: "filesystem"
    ).capture
  end

  def self.mount(...)
    new(...).mount
  end

  # Frees what a step's overlay held on disk -- the upperdir, workdir and the
  # namespace marker -- once the step is done. A namespace mount needs no
  # unmount (it died with its process). The mount directory itself is kept:
  # it holds the step's grade log, which is written from the host side.
  def self.release_namespace_state!(mount_path, log: nil)
    mount_path = Pathname.new(mount_path)
    root = mount_path.dirname.join(".#{mount_path.basename}.overlay")
    return false unless NamespaceMount.marker_path_for(mount_path).file?

    FileUtils.rm_rf(root.to_s)
    log&.call("[immutable_source_checkout] released overlay upper/work state for #{mount_path}")
    true
  rescue SystemCallError => e
    log&.call("[immutable_source_checkout] could not release overlay state for #{mount_path}: #{e.class}: #{e.message}")
    false
  end

  def self.unmounts_under(root, log: nil)
    root = Pathname.new(root)
    return [] unless root.directory?

    mountpoints_under(root).map do |mountpoint|
      unmount(mountpoint, log: log)
    end
  end

  def self.mountpoints_under(root)
    root = Pathname.new(root).expand_path
    return [] unless File.readable?("/proc/self/mountinfo")

    File.readlines("/proc/self/mountinfo", chomp: true).filter_map do |line|
      mountpoint = line.split(" - ", 2).first.to_s.split[4]
      next if mountpoint.blank?

      path = Pathname.new(mountpoint).expand_path
      path if path.to_s == root.to_s || path.to_s.start_with?("#{root}/")
    rescue ArgumentError
      nil
    end.sort_by { |path| -path.to_s.length }
  rescue Errno::ENOENT
    []
  end

  def self.unmount(path, log: nil)
    capture = capture([ "umount", path.to_s ], workdir: Pathname.new(path).dirname)
    message = capture.stderr.presence || capture.stdout.presence
    if capture.success?
      log&.call("[immutable_source_checkout] unmounted overlay workspace #{path}")
      true
    else
      log&.call("[immutable_source_checkout] overlay workspace unmount failed for #{path}: #{message || capture.result.exit_status}")
      false
    end
  end

  def initialize(lower_path:, mount_path:, log: nil)
    @lower_path = Pathname.new(lower_path)
    @mount_path = Pathname.new(mount_path)
    @log = log
  end

  def mount
    unsupported = unsupported_reason
    return fallback(unsupported) if unsupported

    FileUtils.rm_rf(mount_path.to_s)
    FileUtils.rm_rf(overlay_root.to_s)
    FileUtils.mkdir_p(upper_path)
    FileUtils.mkdir_p(work_path)
    FileUtils.mkdir_p(mount_path)
    return mount_in_namespace if self.class.capability.user_namespace?

    capture = self.class.capture(
      [ "mount", "-t", "overlay", "overlay", "-o", mount_options, mount_path.to_s ],
      workdir: mount_path.dirname
    )
    return mounted_result if capture.success?

    FileUtils.rm_rf(mount_path.to_s)
    fallback("overlay mount failed: #{(capture.stderr.presence || capture.stdout.presence || capture.result.exit_status).to_s.strip}")
  rescue SystemCallError => e
    FileUtils.rm_rf(mount_path.to_s)
    fallback("overlay mount failed: #{e.class}: #{e.message}")
  end

  private

  attr_reader :lower_path, :mount_path, :log

  def unsupported_reason
    capability = self.class.capability
    return capability.reason unless capability.available?
    return "prepared checkout lower directory is missing" unless lower_path.directory?

    nil
  end

  # Nothing is mounted now; the marker arms the command wrapper.
  def mount_in_namespace
    unless [ lower_path, upper_path, work_path, mount_path ].none? { |path| path.to_s.match?(/[,:\s]/) }
      FileUtils.rm_rf(overlay_root.to_s)
      return fallback("user-namespace overlay paths must not contain commas, colons or whitespace")
    end

    physical_lower_path = lower_path.realpath
    NamespaceMount.new(physical_lower_path.to_s, upper_path.to_s, work_path.to_s, mount_path.to_s).write_marker!
    log&.call("[immutable_source_checkout] user-namespace overlay workspace prepared at #{mount_path} with lower #{physical_lower_path}")
    Result.new(true, nil, physical_lower_path.to_s, upper_path.to_s, work_path.to_s, mount_path.to_s, :user_namespace)
  end

  def mount_options
    "lowerdir=#{lower_path},upperdir=#{upper_path},workdir=#{work_path}"
  end

  def upper_path
    overlay_root.join("upper")
  end

  def work_path
    overlay_root.join("work")
  end

  def overlay_root
    mount_path.dirname.join(".#{mount_path.basename}.overlay")
  end

  def mounted_result
    log&.call("[immutable_source_checkout] overlay workspace mounted at #{mount_path} with lower #{lower_path}")
    Result.new(true, nil, lower_path.to_s, upper_path.to_s, work_path.to_s, mount_path.to_s)
  end

  def fallback(reason)
    log&.call("[immutable_source_checkout] overlay workspace unavailable; falling back without it: #{reason}")
    Result.new(false, reason, lower_path.to_s, upper_path.to_s, work_path.to_s, mount_path.to_s)
  end
end
