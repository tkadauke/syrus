class GitInfoExclude
  def self.ensure_entry!(repository_path, entry)
    new(repository_path).ensure_entry!(entry)
  end

  def initialize(repository_path)
    @repository_path = Pathname.new(repository_path)
  end

  def ensure_entry!(entry)
    with_directory(@repository_path) do |root|
      with_directory(root.join(".git")) do |git|
        with_directory(git.join("info")) { |info| append_entry(info.join("exclude"), entry) }
      end
    end
  end

  private

  # Pin each parent on Linux. On macOS check each component under the
  # workspace lock and use O_NOFOLLOW on the final open on both platforms.
  def with_directory(path)
    File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |directory|
      raise Errno::ENOTDIR unless directory.stat.directory?

      yield File.directory?("/proc/self/fd") ? Pathname("/proc/self/fd/#{directory.fileno}") : path
    end
  end

  def append_entry(path, entry)
    flags = File::RDWR | File::CREAT | File::APPEND | File::NOFOLLOW | File::NONBLOCK
    File.open(path, flags) do |file|
      raise Errno::EINVAL unless file.stat.file? && file.stat.nlink == 1
      return if file.each_line.any? { |line| line.chomp == entry }

      file.write("\n") unless file.size.zero?
      file.puts(entry)
    end
  end
end
