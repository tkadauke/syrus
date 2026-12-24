require "digest"
require "open3"

module RuntimeRelay
  # A session's working tree as a deterministic manifest: tracked files at
  # their CURRENT content (uncommitted edits included, deletions omitted) plus
  # untracked files that git does not ignore. Used both on the server (to build
  # what gets shipped) and on the worker (to recompute the fingerprint of what
  # was received), so the two ends cannot disagree about how it is derived.
  #
  # What is never shipped, whatever git says:
  #   * `.git` anywhere in a path (history is not needed to build)
  #   * `.syrus/`, `.claude/`, `.codex/`, `.muse/`: Syrus private
  #     state and agent homes (`.syrus.yml` at the root IS shipped)
  #   * `DerivedData` and a top-level `.build/` (build products)
  #   * credential-shaped files: `.env`/`.env.*`, `*.pem`, `*.key`, `*.p8`,
  #     `*.p12`, `id_rsa*`/`id_ed25519*`, `.netrc`, `credentials.json`
  # Symlinks are skipped (a symlink could point outside the tree), as are
  # git submodule checkouts and files that are not valid UTF-8 paths.
  class SourceTree
    class Error < RuntimeRelay::Error
      CODE = "source_error".freeze
    end

    class TooLarge < Error
      CODE = "source_too_large".freeze
    end

    class Unreadable < Error
      CODE = "source_unreadable".freeze
    end

    Entry = Data.define(:path, :sha256, :size, :exec) do
      def to_h = { "path" => path, "sha256" => sha256, "size" => size, "exec" => exec }
    end

    MAX_TOTAL_BYTES = 256 * 1024 * 1024
    MAX_FILE_BYTES = 64 * 1024 * 1024
    MAX_FILES = 20_000
    FINGERPRINT_VERSION = "source-tree-v1".freeze
    SHA256 = /\A[0-9a-f]{64}\z/

    DENIED_SEGMENTS = %w[.git .syrus .claude .codex .muse DerivedData].freeze
    DENIED_TOP_LEVEL = %w[.build].freeze
    DENIED_BASENAMES = [
      /\A\.env(\..*)?\z/, /\.(pem|key|p8|p12)\z/i, /\Aid_(rsa|ed25519|ecdsa|dsa)/, /\A\.netrc\z/, /\Acredentials\.json\z/
    ].freeze

    attr_reader :root, :head, :entries, :skipped

    class << self
      def build(path, **limits) = new(path, **limits).tap(&:scan!)

      def excluded?(relative_path)
        segments = relative_path.to_s.split("/")
        return true if segments.empty?
        return true if segments.any? { |segment| DENIED_SEGMENTS.include?(segment) }
        return true if DENIED_TOP_LEVEL.include?(segments.first)

        DENIED_BASENAMES.any? { |pattern| segments.last.match?(pattern) }
      end

      # HEAD plus a digest of every shipped file's path, content and exec bit.
      # Entries may be Entry values or hashes (a manifest as received).
      def fingerprint_for(head:, entries:)
        digest = Digest::SHA256.new
        digest << FINGERPRINT_VERSION << "\0" << head.to_s << "\n"
        entries.map { |entry| entry.respond_to?(:to_h) ? entry.to_h.stringify_keys : entry }
          .sort_by { |entry| entry["path"].b }
          .each { |entry| digest << "#{entry['path']}\0#{entry['sha256']}\0#{entry['exec'] ? 1 : 0}\n" }
        digest.hexdigest
      end

      # Structural check shared by the server and the worker. Raises Error.
      def validate_path!(path)
        raise Error, "manifest path must be a string" unless path.is_a?(String) && path.valid_encoding?
        raise Error, "manifest path is empty or too long" if path.empty? || path.bytesize > 1024
        raise Error, "absolute path in manifest: #{path.inspect}" if path.start_with?("/") || path.match?(/\A[A-Za-z]:/)
        raise Error, "NUL byte in manifest path" if path.include?("\0")

        segments = path.split("/", -1)
        if segments.any? { |segment| segment.empty? || segment == "." || segment == ".." }
          raise Error, "path traversal in manifest: #{path.inspect}"
        end
        raise Error, "excluded path in manifest: #{path.inspect}" if excluded?(path)
      end
    end

    def initialize(path, max_total_bytes: MAX_TOTAL_BYTES, max_file_bytes: MAX_FILE_BYTES, max_files: MAX_FILES)
      @root = Pathname.new(path.to_s)
      @max_total_bytes = max_total_bytes
      @max_file_bytes = max_file_bytes
      @max_files = max_files
      @entries = []
      @skipped = Hash.new(0)
    end

    def scan!
      raise Unreadable, "source directory is unavailable" unless @root.join(".git").exist?

      real_root = @root.realpath.to_s
      @head = git("rev-parse", "HEAD", ok_failure: true).strip.presence || "none"
      total = 0
      listed_paths.each do |relative|
        next @skipped[:excluded] += 1 if self.class.excluded?(relative) || !relative.valid_encoding?

        stat = lstat(relative) or next # deleted in the working tree: absent from the manifest
        next @skipped[:symlink] += 1 if stat.symlink?
        next @skipped[:not_regular] += 1 unless stat.file?
        raise TooLarge, "#{relative} is #{stat.size} bytes; the per-file limit is #{@max_file_bytes}" if stat.size > @max_file_bytes

        absolute = @root.join(relative)
        next @skipped[:outside] += 1 unless absolute.realpath.to_s.start_with?("#{real_root}/")

        total += stat.size
        raise TooLarge, "source tree exceeds #{@max_total_bytes} bytes" if total > @max_total_bytes
        raise TooLarge, "source tree exceeds #{@max_files} files" if @entries.size >= @max_files

        @entries << Entry.new(path: relative, sha256: Digest::SHA256.file(absolute).hexdigest, size: stat.size,
          exec: stat.executable?)
      end
      @entries.sort_by! { |entry| entry.path.b }
      self
    rescue Errno::ENOENT, Errno::EACCES => e
      raise Unreadable, "source tree could not be read: #{e.message}"
    end

    def fingerprint = @fingerprint ||= self.class.fingerprint_for(head: head, entries: entries)
    def total_bytes = entries.sum(&:size)
    def absolute_path(entry) = @root.join(entry.path)

    private

    def listed_paths
      out = git("ls-files", "-z", "--cached", "--others", "--exclude-standard")
      out.split("\0").reject(&:empty?).uniq.map { |path| path.dup.force_encoding(Encoding::UTF_8) }
    end

    def lstat(relative)
      File.lstat(@root.join(relative).to_s)
    rescue Errno::ENOENT, Errno::ENOTDIR
      nil
    end

    def git(*args, ok_failure: false)
      out, err, status = Open3.capture3({ "GIT_TERMINAL_PROMPT" => "0" }, "git", "-C", @root.to_s, *args, binmode: true)
      return out.force_encoding(Encoding::UTF_8) if status.success?
      return "" if ok_failure

      raise Unreadable, "git #{args.first} failed: #{err.to_s.strip.truncate(300)}"
    end
  end
end
