module BuildCache
  module XcodeCompilerCas
    # Bounded maintenance for one worker's private CAS root. Symlinks are never
    # followed and active namespaces are preserved. Dispatch to storage roots is
    # deliberately left to the host's affinity queue; this object only touches
    # the root on the worker where it is invoked.
    class LocalStore
      ACTIVE_MARKER_GLOB = ".syrus-active-*"

      def initialize(root:, retention_days:, max_bytes:)
        @root = Pathname.new(root.to_s).cleanpath
        @retention_days = Integer(retention_days)
        @max_bytes = Integer(max_bytes)
        raise ArgumentError, "retention_days must be between 1 and 90" unless @retention_days.between?(1, 90)
        raise ArgumentError, "max_bytes must be positive" unless @max_bytes.positive?
      end

      def prune!(now: Time.current)
        removed = []
        candidates.each do |entry|
          next if active?(entry)
          next unless entry.mtime < now - @retention_days.days

          removed << remove(entry)
        end

        while total_bytes > @max_bytes
          entry = candidates.reject { |candidate| active?(candidate) }.min_by(&:mtime)
          break unless entry

          removed << remove(entry)
        end
        summary(removed)
      end

      def clear!(reason:, audit:)
        raise ArgumentError, "reason is required" if reason.to_s.strip.empty?

        removed = candidates.reject { |entry| active?(entry) }.map { |entry| remove(entry) }
        result = summary(removed).merge("reason" => reason.to_s.strip, "root" => @root.to_s)
        audit.call(result)
        result
      end

      private

      def candidates
        return [] unless safe_root? && @root.directory?

        @root.children.select(&:directory?).reject(&:symlink?).flat_map do |trust|
          trust.children.select(&:directory?).reject(&:symlink?).flat_map do |toolchain|
            toolchain.children.select(&:directory?).reject(&:symlink?)
          end
        end
      rescue Errno::ENOENT, Errno::EACCES
        []
      end

      def safe_root?
        @root.absolute? && @root.each_filename.to_a.length >= 3 && !@root.to_s.include?("..")
      end

      def active?(entry)
        entry.glob(ACTIVE_MARKER_GLOB).any?
      end

      def total_bytes
        candidates.sum { |entry| directory_bytes(entry) }
      end

      def directory_bytes(entry)
        entry.find.sum { |path| path.file? && !path.symlink? ? path.size : 0 }
      rescue Errno::ENOENT, Errno::EACCES
        0
      end

      def remove(entry)
        bytes = directory_bytes(entry)
        FileUtils.rm_rf(entry.to_s)
        { "path" => entry.to_s, "bytes" => bytes }
      end

      def summary(removed)
        { "removed_namespaces" => removed.size, "bytes_freed" => removed.sum { |entry| entry.fetch("bytes") } }
      end
    end
  end
end
