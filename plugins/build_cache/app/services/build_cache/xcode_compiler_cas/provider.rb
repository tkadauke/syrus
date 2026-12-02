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
