require "digest"

module BuildCache
  module XcodeCompilerCas
    # Immutable namespace for one trust scope and one exact compiler/SDK target.
    # Never use a checkout path here: the cache is deliberately persistent but
    # may not cross a repository or tenant boundary.
    class Identity
      REQUIRED_TOOLCHAIN_KEYS = %w[
        xcode_version xcode_build swift_driver swift_frontend clang clang_cache
        cas_plugin sdk sdk_build architecture deployment_target
      ].freeze

      attr_reader :tenant_key, :repository_key, :toolchain

      def initialize(tenant_key:, repository_key:, toolchain:)
        @tenant_key = present!(tenant_key, "tenant_key")
        @repository_key = present!(repository_key, "repository_key")
        @toolchain = toolchain.to_h.transform_keys(&:to_s).slice(*REQUIRED_TOOLCHAIN_KEYS)
        missing = REQUIRED_TOOLCHAIN_KEYS.reject { |key| @toolchain[key].to_s.strip != "" }
        raise ArgumentError, "missing Xcode CAS identity fields: #{missing.join(', ')}" if missing.any?
      end

      def trust_partition
        digest(self.class.trust_payload(tenant_key:, repository_key:))
      end

      def toolchain_partition
        digest(self.class.toolchain_payload(toolchain))
      end

      def relative_path
        File.join("trust-#{trust_partition}", "toolchain-#{toolchain_partition}")
      end

      def to_h
        { "tenant_key" => tenant_key, "repository_key" => repository_key, "toolchain" => toolchain }
      end

      private

      class << self
        def trust_payload(tenant_key:, repository_key:)
          "tenant=#{tenant_key}\nrepository=#{repository_key}\n"
        end

        def toolchain_payload(toolchain)
          values = toolchain.to_h.transform_keys(&:to_s)
          REQUIRED_TOOLCHAIN_KEYS.map { |key| "#{key}=#{values.fetch(key)}\n" }.join
        end
      end

      def present!(value, name)
        normalized = value.to_s.strip
        raise ArgumentError, "#{name} is required" if normalized.empty?

        normalized
      end

      def digest(value)
        Digest::SHA256.hexdigest(value)[0, 24]
      end
    end
  end
end
