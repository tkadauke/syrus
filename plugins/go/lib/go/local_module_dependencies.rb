require "pathname"

module Go
  # The repository directories a Go module builds against through local-path
  # `replace` directives: its own go.mod's, plus the enclosing go.work's when
  # the module is one of that workspace's `use` modules.
  #
  # A `replace example.com/lib => ../lib` makes ../lib part of the module's
  # build list, so a change to ../lib's sources or its go.mod/go.sum can break
  # this module (`go: updates to go.mod needed`) without touching a file
  # inside it. Reading the directive is reading a build file the repository
  # declares -- nothing here guesses from imports or names.
  #
  # Paths are root-relative ("cli", "plugins/x/lib", "." for the root).
  # Module-path replacements (`=> example.com/fork v1.2.3`), absolute paths,
  # and paths that climb out of the repository are ignored, as is any
  # missing or unreadable file.
  class LocalModuleDependencies
    MAX_FILE_BYTES = 1_048_576
    LOCAL_PATH = %r{\A\.\.?(/|\z)}

    def self.for(workspace_root:, module_dir:)
      new(workspace_root:, module_dir:).directories
    end

    def initialize(workspace_root:, module_dir:)
      @root = Pathname.new(workspace_root.to_s)
      @module_dir = normalize(module_dir.to_s.presence || ".")
    end

    # Root-relative module directories, plus "go.work" (root-relative path)
    # under #workspace_files when the module resolves through a go.work.
    def directories
      return [] if module_dir.nil? || !root.directory?

      dirs = replacement_dirs(module_dir.join("go.mod"), base: module_dir)
      if (work_file = enclosing_work_file) && workspace_module?(work_file)
        dirs.concat(replacement_dirs(work_file, base: work_file.dirname))
      end
      dirs.map(&:to_s).uniq - [ module_dir.to_s ]
    end

    # The go.work a workspace module resolves through: a change to it changes
    # the module's build list as surely as its own go.mod does.
    def workspace_files
      return [] if module_dir.nil? || !root.directory?

      work_file = enclosing_work_file
      work_file && workspace_module?(work_file) ? [ work_file.to_s ] : []
    end

    private

    attr_reader :root, :module_dir

    def replacement_dirs(relative_file, base:)
      directives(relative_file, "replace").filter_map do |arguments|
        arrow = arguments.index("=>")
        next unless arrow

        target = arguments[arrow + 1]
        next unless target&.match?(LOCAL_PATH)

        normalize(base.join(target))
      end
    end

    def workspace_module?(work_file)
      directives(work_file, "use").any? do |arguments|
        path = arguments.first
        path&.match?(LOCAL_PATH) && normalize(work_file.dirname.join(path)) == module_dir
      end
    end

    # Go looks for go.work in the module directory and each parent; inside a
    # repository checkout the search stops at the repository root.
    def enclosing_work_file
      dir = module_dir
      loop do
        candidate = dir.join("go.work")
        return normalize(candidate) if root.join(candidate).file?
        return nil if dir.to_s == "."

        dir = dir.dirname
      end
    end

    # Arguments of each `<keyword> ...` line and each line of a
    # `<keyword> ( ... )` block, with comments stripped and quotes removed.
    def directives(relative_file, keyword)
      lines = read(relative_file)&.lines || []
      in_block = false
      lines.each_with_object([]) do |line, found|
        tokens = tokenize(line)
        next if tokens.empty?

        if in_block
          tokens == [ ")" ] ? in_block = false : found << tokens
        elsif tokens.first == keyword
          if tokens[1] == "("
            in_block = true
          else
            found << tokens.drop(1)
          end
        end
      end
    end

    # Module paths and file paths never contain "//", so everything from the
    # first one on is a comment.
    def tokenize(line)
      line.sub(%r{//.*}m, "").scan(/"[^"]*"|`[^`]*`|\S+/).map do |token|
        token.match?(/\A(["`]).*\1\z/) ? token[1...-1] : token
      end
    end

    def read(relative_file)
      path = root.join(relative_file)
      return nil unless path.file? && path.size <= MAX_FILE_BYTES

      path.read
    rescue SystemCallError, IOError
      nil
    end

    # Root-relative, cleaned; nil when absolute or outside the repository.
    def normalize(path)
      path = Pathname.new(path.to_s)
      return nil if path.absolute?

      cleaned = path.cleanpath
      return nil if cleaned.each_filename.first == ".."

      cleaned
    end
  end
end
