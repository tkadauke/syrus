# frozen_string_literal: true

module SpecGoToolchain
  module_function

  def command(path: ENV.fetch("PATH", ""), go_mod: Rails.root.join("cli/go.mod"))
    go = executable_path("go", path:)
    return ["go"] if go && system({ "PATH" => path }, go, "version", out: File::NULL, err: File::NULL)

    if executable_path("mise", path:)
      version = go_mod.read[/^go\s+(\S+)$/, 1]
      raise "Could not determine the Go version from #{go_mod}" unless version

      return ["mise", "exec", "go@#{version}", "--", "go"]
    end

    raise "Go toolchain unavailable: install go on PATH or install mise for the cli/go.mod Go version"
  end

  def executable_path(name, path:)
    path.split(File::PATH_SEPARATOR).each do |directory|
      candidate = File.join(directory, name)
      return candidate if File.file?(candidate) && File.executable?(candidate)
    end

    nil
  end
  private_class_method :executable_path
end
