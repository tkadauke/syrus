class PreviewSession
  module ContentSource
    # A directory on disk, jailed to its real path. Symlinks are followed only
    # when the target still lies inside the root, so a link planted in a
    # repository snapshot cannot be used to read the host.
    class Directory < Base
      def initialize(root)
        @root = Pathname.new(root).realpath
      end

      def read(relative_path)
        candidate = @root.join(relative_path.to_s)
        return nil unless candidate.exist?

        real = candidate.realpath
        raise Forbidden, "path escapes the preview root" unless real.to_s.start_with?("#{@root}/")
        return nil unless real.file?

        File.new(content_type: Marcel::MimeType.for(name: real.to_s), body: real.binread)
      rescue Errno::ENOENT, Errno::ELOOP, Errno::ENOTDIR
        nil
      end
    end
  end
end
