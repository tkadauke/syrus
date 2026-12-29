require "shellwords"

# Registers repository-declared merge drivers in a managed clone. Git does not
# load driver commands from .gitattributes because doing so would allow a clone
# to execute arbitrary repository content without an explicit local opt-in.
class GitMergeDrivers
  DRIVER_NAME_PATTERN = /\A[a-zA-Z0-9][a-zA-Z0-9_-]*\z/

  Result = Data.define(:drivers) do
    def registered?(name) = drivers.key?(name.to_s)
  end

  class << self
    def register!(git:, path:)
      root = Pathname.new(path)
      attributes = root.join(".gitattributes")
      return Result.new({}) unless attributes.file?

      registered = driver_names(attributes).each_with_object({}) do |name, result|
        candidates = script_candidates(root, name)
        script = candidates.find { |candidate| candidate.file? && File.executable?(candidate) }
        unless script
          Rails.logger.warn(
            "[GitMergeDrivers] merge=#{name} has no executable driver; looked for #{candidates.join(', ')}"
          )
          next
        end

        command = [ path_prefix, "#{Shellwords.escape(script.expand_path.to_s)} %O %A %B" ].compact.join(" ")
        git.run("config", "merge.#{name}.name", "Repository merge driver #{name}", chdir: root.to_s)
        git.run("config", "merge.#{name}.driver", command, chdir: root.to_s)
        result[name] = command
      end

      Result.new(registered.freeze)
    end

    private

    # Git runs with a cleared environment (see GitRunner), and the driver
    # inherits it, so a driver's `#!/usr/bin/env ruby` searched only the
    # default PATH. Where the interpreter lives elsewhere, as in the worker
    # image, every driver failed and git reported a plain conflict. Git runs
    # driver commands through the shell, so the worker's PATH goes in front.
    def path_prefix
      path = ENV["PATH"].presence
      "PATH=#{Shellwords.escape(path)}" if path
    end

    def driver_names(attributes)
      attributes.each_line
        .flat_map { |line| line.scan(/(?:^|\s)merge=([^\s#]+)/).flatten }
        .uniq
        .select do |name|
          next true if DRIVER_NAME_PATTERN.match?(name)

          Rails.logger.warn("[GitMergeDrivers] merge=#{name} has an invalid driver name; skipping")
          false
        end
    end

    def script_candidates(root, name)
      [ root.join("bin", "merge-#{name}"), root.join("bin", "merge-#{name.tr('_', '-')}") ].uniq
    end
  end
end
