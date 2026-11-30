require "pathname"
require "shellwords"
require "go/local_module_dependencies"

module Go
  class TestGraderType
    DEFAULT_TIMEOUT_MINUTES = 5
    DEFAULT_CHANGED_FILES = [
      "**/*.go",
      "go.mod",
      "go.sum",
      "Makefile"
    ].freeze

    def self.type_name
      "go-test"
    end

    # Files of a locally replaced module that change this module's build.
    REPLACED_MODULE_FILES = [ "**/*.go", "go.mod", "go.sum" ].freeze

    # `workspace_path` is the repository checkout the config was read from,
    # when there is one; it lets the scope follow the module's local-path
    # `replace` directives. Without it the scope is the module's own files.
    def self.grade_steps(config:, default_failures:, workspace_path: nil)
      new(config: config, default_failures: default_failures, workspace_path: workspace_path).grade_steps
    end

    def initialize(config:, default_failures:, workspace_path: nil)
      @config = config.to_h.stringify_keys
      @default_failures = default_failures
      @workspace_path = workspace_path.to_s.strip.presence
    end

    def grade_steps
      [
        Syrus::Host::GraderStep.new(
          name: name,
          display_name: display_name,
          run: command,
          ci: nil,
          phases: phases,
          description: description,
          required: required?,
          timeout_minutes: timeout_minutes,
          when_files_changed: scope,
          junit_output: nil,
          failures: failures,
          base_retry: nil,
          deps: deps,
          metadata: {
            "grader_type" => self.class.type_name,
            "grader_framework" => "go",
            "grader_mode" => "test",
            "filter_capabilities" => {
              "changed_files" => false,
              "failed_cases" => false,
              "ci" => phases.include?("ci"),
              "coverage" => false
            }
          }
        )
      ]
    end

    private

    attr_reader :config, :default_failures, :workspace_path

    def name
      config["name"].to_s.strip.presence || "go-tests"
    end

    def project_path
      config["_syrus_project_path"].to_s.strip.presence
    end

    def module_path
      raw = config["path"].presence || Array(config["paths"]).first.presence || "."
      raw.to_s.strip.presence || "."
    end

    def command
      prefix = "mise exec go@1.26.5 --"
      return "#{prefix} go test ./..." if root_module?

      "#{prefix} sh -c #{single_quote("cd #{Shellwords.escape(root_relative_module_path)} && #{WORKSPACE_FALLBACK} && go test ./...")}"
    end

    # A nested module that the repository's go.work deliberately leaves out
    # (plugin CLI modules are kept out of the workspace on purpose) cannot be
    # resolved through it: `go test ./...` there fails before testing anything
    # ("directory prefix . does not contain modules listed in go.work").
    # `go list ./...` fails the same way, so it is the probe: when the module
    # does not resolve through the workspace, test it on its own. A module that
    # is in the workspace keeps it, so its workspace replacements still apply.
    WORKSPACE_FALLBACK = "{ go list ./... >/dev/null 2>&1 || export GOWORK=off; }".freeze

    def root_module?
      project_path.blank? && module_path == "."
    end

    def root_relative_module_path
      return module_path if project_path.blank? || module_path.start_with?("#{project_path}/")
      return project_path if module_path == "."

      "#{project_path}/#{module_path}"
    end

    def single_quote(value)
      "'#{value.to_s.gsub("'", "'\\\\''")}'"
    end

    def phases
      raw = config["phases"]
      values =
        case raw
        when nil then Syrus::Host::GraderDefaults.default_phases
        when String then [ raw ]
        else Array(raw)
        end
      values.map(&:to_s).map(&:strip).reject(&:empty?)
    end

    def description
      config["description"].to_s.strip.presence || "Go test suite."
    end

    # Single-mode grader type -- a project-label prefix is applied later by
    # TargetGraph::GradePlan.
    def display_name
      config["display_name"].to_s.strip.presence || "Go test"
    end

    def required?
      return true unless config.key?("required")

      ActiveModel::Type::Boolean.new.cast(config["required"])
    end

    def timeout_minutes
      raw = config["timeout_minutes"].presence
      return DEFAULT_TIMEOUT_MINUTES if raw.blank?

      minutes = Integer(raw)
      raise ArgumentError, "timeout_minutes must be positive" unless minutes.positive?

      [ minutes, 90 ].min
    rescue ArgumentError
      raise ArgumentError, "timeout_minutes must be a positive integer"
    end

    def failures
      config["failures"].to_s.strip.presence || default_failures
    end

    def scope
      patterns = Array(config["when_files_changed"]).map(&:to_s).map(&:strip).reject(&:empty?)
      patterns = patterns.presence || DEFAULT_CHANGED_FILES
      own = module_path == "." ? patterns : patterns.map { |pattern| "#{module_path}/#{pattern}" }
      (own + replaced_module_scope).uniq
    end

    # A module that replaces another module with a local path builds against
    # that module's sources and requirements: a dependency bump in the
    # replaced go.mod can leave this module's go.mod untidy, and `go test`
    # here then refuses to run. Its files are therefore this grader's inputs
    # too, expressed relative to the declaring project like every other
    # pattern (the target graph collapses the resulting `..` segments).
    def replaced_module_scope
      return [] if workspace_path.nil?

      dependencies = LocalModuleDependencies.new(workspace_root: workspace_path, module_dir: root_relative_module_path)
      patterns = dependencies.directories.flat_map do |dir|
        REPLACED_MODULE_FILES.map { |file| dir == "." ? file : "#{dir}/#{file}" }
      end
      (patterns + dependencies.workspace_files).map { |path| project_relative(path) }
    end

    def project_relative(root_relative)
      return root_relative if project_path.blank?

      depth = Pathname.new(project_path).each_filename.count
      ([ ".." ] * depth + [ root_relative ]).join("/")
    end

    def deps
      raw = config["deps"] || config["dependencies"]
      refs =
        case raw
        when nil then []
        when String then [ raw ]
        else Array(raw)
        end
      refs.map(&:to_s).map(&:strip).reject(&:empty?)
    end
  end
end
