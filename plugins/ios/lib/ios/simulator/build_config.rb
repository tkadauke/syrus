require "pathname"
require "yaml"
require_relative "errors"

module Ios
  module Simulator
    # Decides what a runtime session builds: the repository's `.syrus.yml`
    # `type: xcodebuild` grader declaration (workspace/project, scheme,
    # destination, extra args) with per-call options layered on top. The
    # validation and defaults are the grader type's own
    # (Ios::XcodebuildGraderType#simulator_build), so a runtime build and the
    # grader build the same thing.
    class BuildConfig
      OPTION_KEYS = %w[workspace project scheme destination args].freeze

      Plan = Data.define(:container_flags, :scheme, :destination, :extra_arguments, :device_name, :os_version)

      class << self
        def resolve(workspace_path, options = {})
          options = (options || {}).to_h.stringify_keys
          config = grader_config(workspace_path).merge(options.slice(*OPTION_KEYS).compact_blank)
          config = autodetect_container(workspace_path, config)
          package = swift_package?(workspace_path, config)
          # A Swift package app has no Xcode container: xcodebuild builds the
          # package in the working directory, so only the scheme is needed.
          config = config.merge("project" => "Package.swift") if package
          build = XcodebuildGraderType.new(config: config, default_failures: nil).simulator_build
          build = build.with(container_flags: []) if package
          if build.extra_arguments.any? { |arg| arg.to_s.match?(/\A-(project|workspace)(=|\z)/) }
            raise InvalidConfiguration, "set project or workspace directly instead of passing a container in args"
          end
          destination = build.destination
          fields = destination_fields(destination)

          Plan.new(
            container_flags: absolutize(workspace_path, build.container_flags),
            scheme: build.scheme,
            destination: destination,
            extra_arguments: build.extra_arguments,
            device_name: options["device_name"].presence || fields["name"],
            os_version: (options["os_version"].presence || version_of(fields["os"]))&.to_s
          )
        rescue ArgumentError => e
          raise InvalidConfiguration.new("cannot determine what to build: #{e.message}", cause_class: e.class.name)
        end

        # The device the default (or configured) grader destination names,
        # so a session boots the same simulator the tests run on.
        def destination_fields(destination)
          destination.to_s.split(",").to_h do |pair|
            key, value = pair.split("=", 2)
            [ key.to_s.strip.downcase, value.to_s.strip ]
          end
        end

        private

        def version_of(raw)
          return nil if raw.blank? || raw.casecmp?("latest")

          raw
        end

        # The first xcodebuild grader in `.syrus.yml`, or {} when there is none.
        def grader_config(workspace_path)
          path = File.join(workspace_path.to_s, ".syrus.yml")
          return {} unless File.file?(path)

          data = YAML.safe_load(File.read(path), aliases: true)
          graders = data.is_a?(Hash) ? Array(data["grade"]) : []
          entry = graders.find { |item| item.is_a?(Hash) && item["type"].to_s == "xcodebuild" }
          entry ? entry.slice(*OPTION_KEYS) : {}
        rescue Psych::Exception
          {}
        end

        # With no grader and no workspace/project option, a single Xcode
        # container at the repository root is unambiguous.
        def autodetect_container(workspace_path, config)
          return config if config["workspace"].present? || config["project"].present?

          root = workspace_path.to_s
          [ "", "*/" ].each do |depth|
            workspaces = relative_matches(root, "#{depth}*.xcworkspace")
            projects = relative_matches(root, "#{depth}*.xcodeproj")
            return config.merge("workspace" => workspaces.first) if workspaces.one?
            return config.merge("project" => projects.first) if workspaces.empty? && projects.one?
            return config if workspaces.any? || projects.any?
          end

          config
        end

        def relative_matches(root, glob)
          Dir.glob(File.join(root, glob)).map { |p| p.delete_prefix("#{root.chomp('/')}/") }
        end

        def swift_package?(workspace_path, config)
          return false if config["workspace"].present? || config["project"].present?

          File.file?(File.join(workspace_path.to_s, "Package.swift"))
        end

        def absolutize(workspace_path, flags)
          flags.each_slice(2).flat_map do |flag, value|
            path = Pathname.new(value.to_s)
            message = "Xcode project or workspace must be a relative path inside the delivered workspace"
            raise InvalidConfiguration, message if path.absolute? || path.each_filename.include?("..")

            root = File.realpath(workspace_path)
            resolved = File.realpath(path, root)
            raise InvalidConfiguration, message unless resolved.start_with?("#{root}/")

            [ flag, resolved ]
          rescue SystemCallError, ArgumentError
            raise InvalidConfiguration, message
          end
        end
      end
    end
  end
end
