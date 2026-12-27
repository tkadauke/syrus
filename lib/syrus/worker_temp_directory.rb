require "fileutils"
require "pathname"

module Syrus
  # Points a Kubernetes worker's TMPDIR at the data root.
  #
  # A worker container's /tmp is the node's root filesystem, which it shares
  # with the kubelet, every image and the database's own temp files. One agent
  # compiling a toolchain there filled it; the node evicted its pods and the
  # database failed writes. The data root is the large workspace volume, so
  # temp files go there instead: every agent, prepare command and grader the
  # worker spawns inherits TMPDIR from this process.
  #
  # Each pod gets its own directory (its old /tmp was per pod too), and a
  # directory nobody has written to in STALE_AFTER belongs to a pod that is
  # gone, so boot removes it.
  module WorkerTempDirectory
    STALE_AFTER = 2 * 86_400

    module_function

    def apply!(env: ENV, now: Time.now)
      return unless env["SYRUS_ROLE"] == "worker"
      return unless env["TMPDIR"].to_s.empty?

      root = Pathname.new(env["SYRUS_DATA_ROOT"] || File.expand_path("~/.syrus")).join("tmp")
      name = env["HOSTNAME"].to_s.empty? ? "worker" : env["HOSTNAME"]
      directory = root.join(name)
      FileUtils.mkdir_p(directory)
      prune_stale(root, keep: directory, now: now)
      env["TMPDIR"] = directory.to_s
    rescue SystemCallError => e
      $stderr.puts "Keeping the default temp directory: cannot use #{directory}: #{e.message}"
      nil
    end

    def prune_stale(root, keep:, now:)
      root.children.each do |child|
        next if child == keep || !child.directory? || child.symlink?
        next unless now - child.mtime > STALE_AFTER

        FileUtils.rm_rf(child)
      rescue SystemCallError
        next
      end
    end
  end
end
