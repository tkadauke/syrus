module BuildCache
  module XcodeCompilerCas
    # Host-local Xcode compiler-CAS provider. It intentionally has no transport
    # API: callers receive only a local path and native Xcode build settings.
    class Provider
      BUILD_SETTINGS = {
        "COMPILATION_CACHE_ENABLE_CACHING" => "YES",
        "COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS" => "YES"
      }.freeze
      FORBIDDEN_REMOTE_KEYS = %w[
        LLVM_CACHE_REMOTE_SERVICE_PLUGIN_PATH LLVM_CACHE_REMOTE_SERVICE_PLUGIN_OPTION
        COMPILATION_CACHE_REMOTE_SERVICE
      ].freeze

      Result = Data.define(:available, :status, :path, :environment, :identity) do
        def available? = available
      end

      # The grader executes in an arbitrary target repository, where loading
      # the Syrus Rails process is neither safe nor possible. Keep the native
      # shell adapter here at the provider boundary so it uses the identical
      # canonical payload as Identity rather than inventing another namespace.
      def self.partition_script
        trust_format = "tenant=%s\\nrepository=%s\\n"
        toolchain_values = {
          "xcode_version" => "syrus_xcode_version", "xcode_build" => "syrus_xcode_build",
          "swift_driver" => "syrus_xcode_swift_driver", "swift_frontend" => "syrus_xcode_swift_frontend",
          "clang" => "syrus_xcode_clang", "clang_cache" => "syrus_xcode_clang_cache",
          "cas_plugin" => "syrus_xcode_cas_plugin", "sdk" => "syrus_xcode_sdk",
          "sdk_build" => "syrus_xcode_sdk_build", "architecture" => "syrus_xcode_arch",
          "deployment_target" => "syrus_xcode_deployment_target"
        }
        toolchain_lines = Identity::REQUIRED_TOOLCHAIN_KEYS.map do |key|
          "  printf '#{key}=%s\\n' \"$#{toolchain_values.fetch(key)}\""
        end.join("\n")
        <<~BASH
          syrus_xcode_trust="$(printf '#{trust_format}' "$syrus_xcode_tenant" "$syrus_xcode_repository" | shasum -a 256 | cut -c1-24)"
          syrus_xcode_toolchain="$({
          #{toolchain_lines}
          } | shasum -a 256 | cut -c1-24)"
        BASH
      end

      def self.forbidden_remote_keys = FORBIDDEN_REMOTE_KEYS

      def initialize(root:)
        @root = Pathname.new(root.to_s).cleanpath
      end

      def resolve(enabled:, identity:)
        return unavailable("disabled") unless enabled
        return unavailable("unsafe_root") unless safe_root?

        path = @root.join(identity.relative_path)
        path.mkpath
        return unavailable("unwritable") unless path.directory? && path.writable?

        environment = BUILD_SETTINGS.merge("COMPILATION_CACHE_CAS_PATH" => path.to_s)
        Result.new(available: true, status: "available", path: path, environment: environment, identity: identity.to_h)
      rescue SystemCallError, ArgumentError
        unavailable("setup_failed")
      end

      private

      def safe_root?
        @root.absolute? && @root.each_filename.to_a.length >= 3 && !@root.to_s.include?("..")
      end

      def unavailable(status)
        Result.new(available: false, status: status, path: nil, environment: {}, identity: nil)
      end
    end
  end
end
