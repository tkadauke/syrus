module Ios
  # Whether a directory holds an iOS app the simulator runtime can build: an
  # Xcode project or workspace (at the root or one level down), or a Swift
  # package that declares an iOS app product (a platform-only library
  # package has nothing to install and launch).
  module ProjectDetector
    XCODE_GLOBS = %w[*.xcodeproj *.xcworkspace */*.xcodeproj */*.xcworkspace].freeze
    PACKAGE_IOS = /\.iOSApplication\b|\biOSApplication\s*\(/

    module_function

    def ios_app?(path)
      return false if path.blank?

      root = File.expand_path(path.to_s)
      return false unless File.directory?(root)

      XCODE_GLOBS.any? { |glob| Dir.glob(File.join(root, glob)).any? } || ios_package?(File.join(root, "Package.swift"))
    end

    def ios_package?(manifest)
      File.file?(manifest) && File.read(manifest, 256 * 1024).match?(PACKAGE_IOS)
    rescue SystemCallError
      false
    end
  end
end
