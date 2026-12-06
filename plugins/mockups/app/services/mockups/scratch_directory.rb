require "fileutils"

module Mockups
  # Jails all file reads/writes to
  # <ChatWorkspace.path_for(chat_session)>/previews/<panel_id>/ so the
  # write/edit MCP tools can never escape into the rest of the persistent
  # chat workspace, the attached repository checkout, or another panel's
  # scratch files. Delegates the actual jailing to Syrus::PathJail, the
  # shared helper also used by ChatWorkspace for repository paths.
  class ScratchDirectory
    class InvalidPath < StandardError; end

    MAX_FILE_BYTES = 2.megabytes

    def initialize(chat_session, panel_id)
      @root = Syrus::Host::ChatWorkspace.path_for(chat_session).join("previews", panel_id.to_s).cleanpath
    end

    attr_reader :root

    # Resolves relative_path within root, raising InvalidPath for anything
    # blank, empty after cleaning, or that escapes root (absolute paths,
    # "../" traversal, or any existing symlink component).
    def resolve(relative_path)
      path = Syrus::Host::PathJail.resolve!(root, relative_path)
      reject_symlink_components!(path)
      path
    rescue Syrus::Host::PathJailEscape => e
      case e.reason
      when :blank
        raise InvalidPath, "path is required"
      else
        raise InvalidPath, "#{relative_path.inspect} resolves outside the panel's scratch directory"
      end
    end

    def write(relative_path, content)
      content = content.to_s
      if content.bytesize > MAX_FILE_BYTES
        raise InvalidPath, "#{relative_path.inspect} is #{content.bytesize} bytes, over the #{MAX_FILE_BYTES}-byte scratch file limit"
      end

      path = resolve(relative_path)
      FileUtils.mkdir_p(path.dirname)
      File.write(path, content)
      path
    end

    # Same old_string/new_string replacement contract as the harness's own
    # Edit tool: old_string must appear exactly once unless replace_all is
    # set. Returns the number of replacements made.
    def edit(relative_path, old_string, new_string, replace_all: false)
      path = resolve(relative_path)
      raise InvalidPath, "#{relative_path.inspect} does not exist in the scratch directory yet -- use write first" unless path.file?
      raise InvalidPath, "old_string must not be empty" if old_string.blank?

      content = File.read(path)
      occurrences = content.scan(old_string).length
      raise InvalidPath, "old_string was not found in #{relative_path.inspect}" if occurrences.zero?
      if occurrences > 1 && !replace_all
        raise InvalidPath, "old_string appears #{occurrences} times in #{relative_path.inspect} -- pass replace_all: true or include more surrounding context to make it unique"
      end

      # Block form: a replacement string would have its backslash sequences
      # (\0, \&, \\) interpreted, altering JavaScript or regex text.
      updated = replace_all ? content.gsub(old_string) { new_string } : content.sub(old_string) { new_string }
      if updated.bytesize > MAX_FILE_BYTES
        raise InvalidPath, "#{relative_path.inspect} would be #{updated.bytesize} bytes, over the #{MAX_FILE_BYTES}-byte scratch file limit"
      end

      File.write(path, updated)
      replace_all ? occurrences : 1
    end

    def exist?(relative_path)
      resolve(relative_path).file?
    rescue InvalidPath
      false
    end

    # relative_path => absolute Pathname, for every file currently in the
    # scratch directory (empty hash if the directory hasn't been written to
    # yet).
    def files
      return {} unless root.directory?

      Pathname.glob(root.join("**", "*"), File::FNM_DOTMATCH)
        .select { |file| regular_file_without_symlinks?(file) }
        .each_with_object({}) do |file, acc|
          acc[file.relative_path_from(root).to_s] = file
        end
    end

    private

    def reject_symlink_components!(path)
      relative_path = path.relative_path_from(root)
      current = root
      relative_path.each_filename do |part|
        current = current.join(part)
        raise InvalidPath, "#{relative_path} resolves outside the panel's scratch directory" if current.symlink?
      end
    end

    def regular_file_without_symlinks?(path)
      resolve(path.relative_path_from(root).to_s)
      path.lstat.file?
    rescue InvalidPath, Errno::ENOENT
      false
    end
  end
end
