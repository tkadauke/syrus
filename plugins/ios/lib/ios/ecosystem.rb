module Ios
  class Ecosystem
    class << self
      def key = :ios
      def display_name = "iOS"

      def detect_prepare(context)
        return [] unless context.repo_path
        detected = PrepareDetector.detect?(context.repo_path)

        [ Syrus::Host::EcosystemPreparePlan.new(
          detected:,
          commands: detected ? PrepareDetector.prepare_commands(context.repo_path) : [],
          version_file: nil,
          span_labels: [],
          label: display_name
        ) ]
      end
    end
  end

  class XcodebuildEcosystem
    class << self
      def key = :xcodebuild
      def display_name = "Xcodebuild"
      def grader_types(context)
        return nil if context.config.nil?

        XcodebuildGraderType.grade_steps(config: context.config, default_failures: context.default_failures)
      end
    end
  end

  class SwiftpmEcosystem
    class << self
      def key = :swiftpm
      def display_name = "Swift Package Manager"
      def grader_types(context)
        return nil if context.config.nil?

        SwiftpmGraderType.grade_steps(config: context.config, default_failures: context.default_failures)
      end
    end
  end

  class IosBetaEcosystem
    class << self
      def key = :ios_beta
      def display_name = "iOS beta (TestFlight or Zealot)"

      def deploy_types(context)
        return nil if context.config.nil?

        BetaDeployType.plan(config: context.config)
      rescue ArgumentError => e
        raise Syrus::Host::CapabilityValidationError, e.message
      end
    end
  end

  # The pre-rename name of `ios_beta`, kept so existing `.syrus.yml` files
  # still parse. `destination` defaults to `zealot`, so behaviour is unchanged.
  class ZealotEcosystem < IosBetaEcosystem
    class << self
      def key = :zealot_ios
      def display_name = "Zealot (iOS ad hoc)"
    end
  end
end
