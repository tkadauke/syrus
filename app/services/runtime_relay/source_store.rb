require "digest"
require "fileutils"
require "json"
require "securerandom"

module RuntimeRelay
  # Worker-side storage for delivered session source. Layout per session:
  #
  #   <root>/<session>/tree/            the current working tree (the build path)
  #   <root>/<session>/manifest.json    fingerprint + entries of `tree/`
  #   <root>/<session>/installing       suppresses status while those two paths may differ
  #   <root>/<session>/incoming/        received blobs / manifest parts awaiting commit
  #   <root>/<session>/tree/.syrus/DerivedData   kept across updates (see swap)
  #
  # A commit assembles the new tree in a staging directory, verifies every
  # file's SHA-256 and the manifest fingerprint, and only then swaps it in with
  # renames, so a failed or tampered transfer never leaves a half-written tree.
  # Unchanged files are hard-linked from the previous tree (same inode, same
  # mtime), which keeps Xcode's incremental builds incremental.
  #
  # Only regular files named by a validated manifest are ever created: there is
  # no archive extraction, so absolute paths, `..` segments and symlinks cannot
  # be smuggled in, and every destination is re-checked against the staging root.
  class SourceStore
    INSTALL_MARKER = "installing".freeze
    class Error < RuntimeRelay::Error
      CODE = "source_error".freeze
    end

    class Tampered < Error
      CODE = "source_tampered".freeze
    end

    class FingerprintMismatch < Error
      CODE = "fingerprint_mismatch".freeze
    end

    class MissingBlob < Error
      CODE = "missing_blob".freeze
    end

    class LimitExceeded < Error
      CODE = "source_too_large".freeze
    end

    SESSION_PATTERN = /\A[A-Za-z0-9_-]{1,64}\z/
    TRANSFER_PATTERN = /\A[A-Za-z0-9_-]{1,64}\z/
    MAX_PART_BYTES = 128 * 1024
    ORPHAN_TTL = 24 * 60 * 60
    LIVE_GRACE = 10 * 60
    SWEEP_BATCH = 50

    attr_reader :root

    def self.default_root
      ENV["SYRUS_RELAY_SOURCE_ROOT"].presence || File.join(Dir.home, ".syrus", "runtime-source")
    end

    def initialize(root: self.class.default_root, max_total_bytes: SourceTree::MAX_TOTAL_BYTES,
                   max_files: SourceTree::MAX_FILES, max_file_bytes: SourceTree::MAX_FILE_BYTES, clock: -> { Time.now })
      @root = Pathname.new(root.to_s)
      @max_total_bytes = max_total_bytes
      @max_files = max_files
      @max_file_bytes = max_file_bytes
      @clock = clock
      @mutexes = Hash.new { |hash, key| hash[key] = Mutex.new }
      @touch_generations = {}
      @sweep_generation = 0
      @incarnation = SecureRandom.uuid
      @guard = Mutex.new
    end

    def tree_path(session) = session_dir(session).join("tree")

    # { fingerprint, shas, partials, local_path }: what the worker already
    # holds, so the sender ships only missing bytes and resumes partial blobs.
    def status(session)
      session_mutex(session).synchronize do
        touch(session)
        manifest = read_manifest(session)
        have = Array(manifest&.fetch("entries", nil)).map { |entry| entry["sha256"] }
        have |= incoming_shas(session)
        current = manifest && tree_path(session).directory?
        { "fingerprint" => current ? manifest["fingerprint"] : nil, "shas" => have.uniq,
          "partials" => incoming_part_offsets(session), "local_path" => tree_path(session).to_s }
      end
    end

    # Receives one part of one blob. Parts must arrive in order; the final part
    # makes the blob visible only after its digest matches its name.
    def put_part(session, sha256:, offset:, data:, final:)
      raise Tampered, "invalid blob digest" unless sha256.to_s.match?(SourceTree::SHA256)

      bytes = begin
        Base64.strict_decode64(data.to_s)
      rescue ArgumentError
        raise Tampered, "blob part is not valid base64"
      end
      raise LimitExceeded, "blob part exceeds #{MAX_PART_BYTES} bytes" if bytes.bytesize > MAX_PART_BYTES

      with_session(session) do
        dir = incoming_dir(session).tap { |path| FileUtils.mkdir_p(path) }
        part = dir.join("#{sha256}.part")
        size = part.exist? ? part.size : 0
        raise Tampered, "blob part out of order (have #{size}, got offset #{offset})" unless size == offset.to_i
        raise LimitExceeded, "blob exceeds #{@max_file_bytes} bytes" if size + bytes.bytesize > @max_file_bytes
        if incoming_bytes(dir) + bytes.bytesize > @max_total_bytes
          raise LimitExceeded, "incoming source exceeds #{@max_total_bytes} bytes"
        end

        File.open(part, "ab") { |file| file.write(bytes) }
        if final
          actual = Digest::SHA256.file(part).hexdigest
          unless actual == sha256
            FileUtils.rm_f(part)
            raise Tampered, "blob content does not match its digest"
          end
          File.rename(part, dir.join(sha256))
        end
        { "received" => size + bytes.bytesize }
      end
    end

    # One slice of the manifest of a pending transfer (too large for one RPC).
    def put_manifest_part(session, transfer:, seq:, entries:)
      raise Error, "invalid transfer id" unless transfer.to_s.match?(TRANSFER_PATTERN)
      raise Error, "manifest part must be an array" unless entries.is_a?(Array)

      with_session(session) do
        dir = incoming_dir(session).tap { |path| FileUtils.mkdir_p(path) }
        File.write(dir.join("manifest-#{transfer}-#{Integer(seq)}.json"), JSON.generate(entries))
        { "stored" => entries.size }
      end
    end

    def commit(session, transfer:, parts:, head:, fingerprint:)
      raise Error, "invalid transfer id" unless transfer.to_s.match?(TRANSFER_PATTERN)

      with_session(session) do
        entries = load_manifest_parts(session, transfer, Integer(parts))
        validate_manifest!(entries)
        actual = SourceTree.fingerprint_for(head: head, entries: entries)
        raise FingerprintMismatch, "manifest does not match the announced fingerprint" unless actual == fingerprint

        install!(session, entries, head: head, fingerprint: fingerprint)
      ensure
        clear_incoming!(session)
      end
    end

    # Drops the recorded manifest so the next transfer starts from nothing
    # (used when an earlier swap was interrupted and the tree cannot be trusted).
    def reset(session)
      with_session(session) do
        FileUtils.rm_f(session_dir(session).join("manifest.json"))
        FileUtils.rm_f(session_dir(session).join(INSTALL_MARKER))
      end
      { "reset" => true }
    end

    # Removes a session's source and DerivedData.
    def cleanup(session)
      with_session(session) do
        existed = session_dir(session).exist?
        FileUtils.rm_rf(session_dir(session))
        { "removed" => existed }
      end
    end

    # Removes session directories that are neither in `live` nor recently
    # used. Bounded per call so a large backlog cannot stall a request.
    def sweep(live:, cutoff:, generation:, incarnation:, grace: LIVE_GRACE)
      sweep_expired!(live: live, cutoff: cutoff, generation: generation, incarnation: incarnation, ttl: grace)
    end

    # Captures an age cutoff and advances a worker-local ordering boundary
    # before the server reads its live-session list. The generation, unlike a
    # wall clock, cannot move backwards while the worker process is alive.
    def sweep_marker
      @guard.synchronize do
        @sweep_generation += 1
        { "cutoff" => @clock.call, "generation" => @sweep_generation, "incarnation" => @incarnation }
      end
    end

    # Age-based orphan sweep. The authoritative live list and its preceding
    # worker-local generation boundary are required: an unrelated status
    # request must not expire an active idle session, and a concurrent start
    # touches its source after the boundary. An incarnation mismatch makes a
    # marker from a previous worker process stutter. The per-session mutex
    # closes the check/delete race.
    def sweep_expired!(live:, cutoff:, generation:, incarnation:, ttl: ORPHAN_TTL)
      return { "removed" => [] } unless incarnation.to_s == @incarnation

      live = Array(live).map(&:to_s)
      removed = []
      each_session_dir do |dir|
        break if removed.size >= SWEEP_BATCH

        name = dir.basename.to_s
        next if live.include?(name)

        session_mutex(name).synchronize do
          next unless dir.directory?
          next if touched_since?(name, generation) || (cutoff - mtime(dir)) < ttl

          FileUtils.rm_rf(dir)
          removed << name
        end
      end
      { "removed" => removed }
    end

    def sessions = each_session_dir.map { |dir| dir.basename.to_s }

    private

    def session_dir(session)
      raise Error, "invalid session id" unless session.to_s.match?(SESSION_PATTERN)

      @root.join(session.to_s)
    end

    def incoming_dir(session) = session_dir(session).join("incoming")

    def with_session(session, &block)
      session_mutex(session).synchronize do
        FileUtils.mkdir_p(session_dir(session))
        touch(session)
        block.call
      end
    end

    def session_mutex(session)
      session_dir(session)
      @guard.synchronize { @mutexes[session.to_s] }
    end

    def touch(session)
      dir = session_dir(session)
      return unless dir.exist?

      FileUtils.touch(dir)
      @guard.synchronize { @touch_generations[session.to_s] = @sweep_generation }
    end

    def touched_since?(session, generation)
      @guard.synchronize { @touch_generations.fetch(session.to_s, -1) >= Integer(generation) }
    end

    def mtime(path) = File.mtime(path)

    def each_session_dir
      return enum_for(:each_session_dir) unless block_given?
      return unless @root.directory?

      @root.children.select(&:directory?).select { |dir| dir.basename.to_s.match?(SESSION_PATTERN) }.each { |dir| yield dir }
    end

    # An interrupted install may have crossed either side of the tree/manifest
    # rename boundary. Never advertise either version until a later successful
    # install removes the marker.
    def read_manifest(session)
      return nil if session_dir(session).join(INSTALL_MARKER).exist?

      path = session_dir(session).join("manifest.json")
      path.file? ? JSON.parse(path.read) : nil
    rescue JSON::ParserError
      nil
    end

    def incoming_shas(session)
      dir = incoming_dir(session)
      return [] unless dir.directory?

      dir.children.map { |child| child.basename.to_s }.select { |name| name.match?(SourceTree::SHA256) }
    end

    def incoming_part_offsets(session)
      dir = incoming_dir(session)
      return {} unless dir.directory?

      dir.children.each_with_object({}) do |child, offsets|
        name = child.basename.to_s
        sha = name.delete_suffix(".part") if name.end_with?(".part")
        offsets[sha] = child.size if sha&.match?(SourceTree::SHA256) && child.file?
      end
    end

    def incoming_bytes(dir) = dir.children.sum { |child| child.file? ? child.size : 0 }

    def clear_incoming!(session)
      FileUtils.rm_rf(incoming_dir(session))
    end

    def load_manifest_parts(session, transfer, parts)
      raise Error, "manifest has no parts" unless parts.positive?

      entries = (0...parts).flat_map do |seq|
        path = incoming_dir(session).join("manifest-#{transfer}-#{seq}.json")
        raise Error, "manifest part #{seq} is missing" unless path.file?

        JSON.parse(path.read)
      end
      raise LimitExceeded, "manifest exceeds #{@max_files} files" if entries.size > @max_files

      entries
    rescue JSON::ParserError
      raise Error, "manifest part is not valid JSON"
    end

    def validate_manifest!(entries)
      seen = {}
      directories = {}
      total = 0
      entries.each do |entry|
        raise Error, "manifest entry must be an object" unless entry.is_a?(Hash)
        raise Error, "manifest entry has unexpected type #{entry['type'].inspect}" if entry.key?("type")

        path = entry["path"]
        SourceTree.validate_path!(path)
        raise Error, "duplicate manifest path #{path.inspect}" if seen[path]
        raise Error, "manifest sha256 is invalid for #{path.inspect}" unless entry["sha256"].to_s.match?(SourceTree::SHA256)
        raise Error, "manifest size is invalid for #{path.inspect}" unless entry["size"].is_a?(Integer) && entry["size"] >= 0
        raise LimitExceeded, "#{path} exceeds #{@max_file_bytes} bytes" if entry["size"] > @max_file_bytes

        seen[path] = true
        total += entry["size"]
        segments = path.split("/")
        (1...segments.size).each { |count| directories[segments.first(count).join("/")] = true }
      end
      raise LimitExceeded, "source tree exceeds #{@max_total_bytes} bytes" if total > @max_total_bytes

      conflict = seen.keys.find { |path| directories[path] }
      raise Error, "manifest path #{conflict.inspect} is both a file and a directory" if conflict
    end

    def install!(session, entries, head:, fingerprint:)
      dir = session_dir(session)
      tree = tree_path(session)
      staging = dir.join("staging-#{SecureRandom.hex(6)}")
      old_entries = read_manifest(session)&.fetch("entries", nil) || []
      old_by_path = old_entries.to_h { |entry| [ entry["path"], entry["sha256"] ] }
      old_by_sha = old_entries.to_h { |entry| [ entry["sha256"], entry["path"] ] }
      stats = { "linked" => 0, "written" => 0 }
      File.write(dir.join(INSTALL_MARKER), fingerprint)
      begin
        FileUtils.mkdir_p(staging)
        real_staging = staging.realpath.to_s
        entries.each { |entry| place_file(entry, staging, real_staging, session, old_by_path, old_by_sha, stats) }
        swap!(dir, tree, staging)
      rescue StandardError
        FileUtils.rm_rf(staging)
        raise
      end

      write_manifest(session, "fingerprint" => fingerprint, "head" => head, "entries" => entries.map { |e| e.slice("path", "sha256", "size", "exec") })
      FileUtils.rm_f(dir.join(INSTALL_MARKER))
      stats.merge("local_path" => tree.to_s, "fingerprint" => fingerprint, "files" => entries.size,
        "bytes" => entries.sum { |entry| entry["size"] })
    end

    def place_file(entry, staging, real_staging, session, old_by_path, old_by_sha, stats)
      destination = staging.join(entry["path"])
      FileUtils.mkdir_p(destination.dirname)
      unless destination.dirname.realpath.to_s == real_staging || destination.dirname.realpath.to_s.start_with?("#{real_staging}/")
        raise Tampered, "path escapes the staging directory: #{entry['path']}"
      end
      raise Tampered, "refusing to overwrite #{entry['path']}" if File.exist?(destination) || File.symlink?(destination)

      # Same path first, then any old-tree file with the same digest, so renames
      # and copies of content the worker already holds need no re-send.
      previous = tree_path(session).join(entry["path"])
      unless old_by_path[entry["path"]] == entry["sha256"] && regular_unlinked?(previous) && matches?(previous, entry)
        moved_from = old_by_sha[entry["sha256"]]
        previous = moved_from ? tree_path(session).join(moved_from) : nil
      end
      if previous && regular_unlinked?(previous) && matches?(previous, entry)
        File.link(previous, destination)
        stats["linked"] += 1
      else
        blob = incoming_dir(session).join(entry["sha256"])
        raise MissingBlob, "blob for #{entry['path']} was not delivered" unless blob.file?

        FileUtils.cp(blob, destination)
        raise Tampered, "#{entry['path']} does not match its manifest digest" unless matches?(destination, entry)

        stats["written"] += 1
      end
      File.chmod(entry["exec"] ? 0o755 : 0o644, destination)
    end

    def regular_unlinked?(path) = path.file? && !path.symlink?

    def matches?(path, entry)
      path.size == entry["size"] && Digest::SHA256.file(path).hexdigest == entry["sha256"]
    end

    # Swap by rename. DerivedData moves from the old tree into the new one
    # first so builds stay incremental; if the swap fails the move is undone.
    def swap!(dir, tree, staging)
      derived = tree.join(".syrus", "DerivedData")
      moved = false
      if derived.directory?
        FileUtils.mkdir_p(staging.join(".syrus"))
        File.rename(derived, staging.join(".syrus", "DerivedData"))
        moved = true
      end
      trash = dir.join("trash-#{SecureRandom.hex(6)}")
      begin
        File.rename(tree, trash) if tree.exist?
        File.rename(staging, tree)
      rescue StandardError
        File.rename(trash, tree) if trash.exist? && !tree.exist?
        File.rename(staging.join(".syrus", "DerivedData"), derived) if moved && staging.join(".syrus", "DerivedData").exist?
        raise
      end
      FileUtils.rm_rf(trash)
    end

    def write_manifest(session, data)
      path = session_dir(session).join("manifest.json")
      temp = session_dir(session).join("manifest.json.#{SecureRandom.hex(4)}")
      File.write(temp, JSON.generate(data))
      File.rename(temp, path)
    end
  end
end
