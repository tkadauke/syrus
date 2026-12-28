# frozen_string_literal: true

module SpecGoToolchain
  module_function

  def command(path: ENV.fetch("PATH", ""), go_mod: Rails.root.join("cli/go.mod"))
    return ["go"] if executable?("go", path:)

    if executable?("mise", path:)
      version = go_mod.read[/^go\s+(\S+)$/, 1]
      raise "Could not determine the Go version from #{go_mod}" unless version

      return ["mise", "exec", "go@#{version}", "--", "go"]
    end

    raise "Go toolchain unavailable: install go on PATH or install mise for the cli/go.mod Go version"
  end

  def executable?(name, path:)
    path.split(File::PATH_SEPARATOR).any? do |directory|
      candidate = File.join(directory, name)
      File.file?(candidate) && File.executable?(candidate)
    end
  end
  private_class_method :executable?
end
