require "json"

module Monitors
  # Type-checks the TypeScript of a definition and of shared modules when a
  # version is saved (DOC-49 4.3). A type error refuses the save, as a typed
  # Refusal with the diagnostic's position and code. The checker is a Node
  # process (runner/typecheck.mjs) that sees only the sources it is given and
  # the declarations of the script context, so a script cannot import a file
  # system or network module and still save.
  #
  # Scripts are checked as the function they are used as: a step's script as a
  # ScriptStepFunction, an assertion's as a ScriptAssertionFunction, so a
  # script that takes the wrong context or has no function to call is refused.
  module ScriptTypeCheck
    CHECKER_PATH = File.expand_path("../../../runner/typecheck.mjs", __dir__)
    TIMEOUT = 60
    EXPORT_PATTERN = /\A[A-Za-z_$][A-Za-z0-9_$]*\z/

    # One script in a definition: where it is, and what it asks to be run.
    Unit = Data.define(:path, :source, :module_name, :export, :function_type)

    # Refusals for the scripts of `definition`, whose shared modules are pinned
    # to the versions its `modules` list names. Empty when the definition has no
    # scripts and no modules to check.
    def self.definition(definition, node: "node")
      units = units_of(definition)
      modules = pinned_modules(definition)
      return [] if units.empty? && modules.empty?

      files = {}
      origins = {}
      checks = units.each_with_index.each_with_object({}) do |(unit, index), memo|
        entry = unit.source ? inline_check(unit, index, files, origins) : module_check(unit)
        memo["c#{index}.ts"] = entry
        origins["c#{index}"] = unit.path
      end
      module_origins = modules.keys.each_with_index.to_h { |name, index| [ "monitor:#{name}", [ "modules", index ] ] }
      run(files.merge(checks), modules, origins.merge(module_origins), node: node)
    end

    # Refusals for one shared module's source, checked beside the current source
    # of every other module it may import.
    def self.shared_module(name:, source:, node: "node")
      others = SharedModule.includes(:current_version).where.not(name: name).filter_map do |other|
        [ other.name, other.source ] if other.source
      end.to_h
      run({}, others.merge(name => source), { "monitor:#{name}" => [ "source" ] }, node: node, only: "monitor:#{name}")
    end

    def self.units_of(definition)
      %w[steps teardown].flat_map do |key|
        Array(definition[key]).each_with_index.flat_map { |step, index| step_units(step, [ key, index ]) }
      end
    end

    def self.step_units(step, path)
      config = step["config"].to_h
      units = []
      units << unit_from(config, path + [ "config" ], "ScriptStepFunction") if step["type"] == "script"
      inner = config["step"].to_h
      units << unit_from(inner["config"].to_h, path + [ "config", "step", "config" ], "ScriptStepFunction") if step["type"] == "poll" && inner["type"] == "script"
      Array(step["assertions"]).each_with_index do |assertion, index|
        units << unit_from(assertion, path + [ "assertions", index ], "ScriptAssertionFunction") if assertion.is_a?(Hash) && assertion["type"] == "script"
      end
      units.compact
    end

    def self.unit_from(config, path, function_type)
      if config["source"].is_a?(String)
        Unit.new(path: path + [ "source" ], source: config["source"], module_name: nil, export: "default", function_type: function_type)
      elsif config["module"].is_a?(String) && config["export"].to_s.match?(EXPORT_PATTERN)
        Unit.new(path: path + [ "export" ], source: nil, module_name: config["module"], export: config["export"], function_type: function_type)
      end
    end

    def self.pinned_modules(definition)
      Array(definition["modules"]).each_with_object({}) do |entry, memo|
        version = SharedModule.find_by(name: entry["name"])&.versions&.find_by(number: entry["version"])
        memo[entry["name"]] = version.source if version
      end
    end

    def self.inline_check(unit, index, files, origins)
      files["s#{index}.ts"] = unit.source
      origins["s#{index}"] = unit.path
      "import main from \"./s#{index}\"; const check: #{unit.function_type} = main;"
    end

    def self.module_check(unit)
      "import { #{unit.export} } from \"monitor:#{unit.module_name}\"; const check: #{unit.function_type} = #{unit.export};"
    end

    def self.run(files, modules, origins, node:, only: nil)
      output = invoke(node, JSON.generate(files: files, modules: modules))
      return [ Refusal.new(:type_checker_failed) ] if output.nil?
      return [ Refusal.new(:type_checker_unavailable) ] if output["unavailable"]

      diagnostics = Array(output["diagnostics"])
      diagnostics = diagnostics.select { |diagnostic| diagnostic["file"] == only } if only
      diagnostics.map { |diagnostic| refusal_for(diagnostic, origins) }.uniq
    end

    def self.refusal_for(diagnostic, origins)
      file = diagnostic["file"].to_s
      module_name = file.delete_prefix("monitor:") if file.start_with?("monitor:")
      Refusal.new(:script_type_error,
        path: origins.fetch(file, []), module: module_name, line: diagnostic["line"], column: diagnostic["column"],
        ts_code: diagnostic["code"], message: diagnostic["message"].to_s)
    end

    # The checker's JSON answer, or nil when it could not run or crashed.
    def self.invoke(node, input)
      Dir.mktmpdir("monitor-type-check") do |dir|
        capture = Syrus::Host::ProcessRunner.new(
          env: Syrus::Host::ProcessRunner.forwarded_env(%w[PATH]),
          command: [ node, CHECKER_PATH ], stdin_data: input,
          mounts: Syrus::Host::ProcessRunner.mounts(dir, read_only: [ Rails.root ]),
          network: "grader", timeout: TIMEOUT, kind: "runtime_probe"
        ).capture
        capture.success? ? JSON.parse(capture.stdout) : nil
      end
    rescue SystemCallError, JSON::ParserError
      nil
    end
  end
end
