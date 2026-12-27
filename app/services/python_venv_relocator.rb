# A prepared workspace is built in one directory and reused from copies
# elsewhere (prepare caches, prepared archives, hardlinked grader checkouts).
# A virtualenv's console scripts name their interpreter by absolute path, so
# a copy's pytest would exec a .venv that no longer exists. Rewrite those
# shebangs to uv's relocatable trampoline, which runs the python next to the
# script wherever the tree lands.
class PythonVenvRelocator
  VENV_DIRS = %w[.venv venv].freeze
  SHEBANG = %r{\A#!(/\S*/bin/(python[0-9.]*))[ \t]*\r?\n}
  SHELL_SHEBANG = %r{\A#!/bin/sh\r?\n'''exec' ['"]?(/[^'"\s]*/bin/(python[0-9.]*))['"]? "\$0" "\$@"\r?\n' '''\r?\n}
  TRAMPOLINE = "#!/bin/sh\n'''exec' \"$(dirname -- \"$(realpath -- \"$0\")\")\"/'%s' \"$0\" \"$@\"\n' '''\n".freeze

  def self.relocate!(root)
    new(root).relocate!
  end

  def initialize(root)
    @root = Pathname.new(root)
  end

  def relocate!
    VENV_DIRS.sum do |venv|
      bin = @root.join(venv, "bin")
      next 0 unless bin.directory?

      bin.children.count { |file| relocate_script(file, bin) }
    end
  end

  private

  def relocate_script(file, bin)
    return false if file.symlink? || !file.file?

    content = file.binread
    match = content.match(SHEBANG) || content.match(SHELL_SHEBANG)
    return false unless match && Pathname.new(match[1]).dirname.basename.to_s == bin.basename.to_s &&
      Pathname.new(match[1]).dirname.dirname.basename.to_s == bin.dirname.basename.to_s

    rewritten = format(TRAMPOLINE, match[2]) + content.byteslice(match[0].bytesize..)
    replace(file, rewritten)
    true
  rescue SystemCallError
    false
  end

  # Write a new file and rename it over the script: the original may be a
  # hardlink shared with another checkout, which must keep its own content.
  def replace(file, content)
    mode = file.stat.mode & 0o7777
    tmp = file.dirname.join(".#{file.basename}.relocate-#{SecureRandom.hex(4)}")
    tmp.binwrite(content)
    tmp.chmod(mode)
    File.rename(tmp, file)
  ensure
    tmp&.delete if tmp&.exist?
  end
end
