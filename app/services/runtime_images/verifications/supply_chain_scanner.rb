module RuntimeImages
  module Verifications
    class SupplyChainScanner
      # The scanner ran but has no vulnerability database yet (never
      # downloaded on this worker, or offline). Still a ProviderError, so a
      # verification fails closed on it; the recurring sweep tells it apart
      # from a broken scanner and skips the round instead.
      class DatabaseUnavailable < ProviderError; end

      Scan = Data.define(:sbom, :report, :scanner_name, :scanner_version, :database_version, :scanned_at)
      OUTPUT_LIMIT = 32.megabytes
      TIMEOUT = 10.minutes

      def initialize(built_images: BuiltImages.new, runner: nil)
        @built_images = built_images
        @runner = runner || method(:run)
      end

      def call(image)
        @built_images.acquire_for_verification(image) do |reference|
          identity = json_command([ "trivy", "version", "--format", "json" ])
          sbom = json_command([ "trivy", "image", "--quiet", "--format", "cyclonedx", reference ])
          report = json_command([ "trivy", "image", "--quiet", "--format", "json", "--scanners", "vuln", "--list-all-pkgs", reference ])
          Scan.new(sbom: sbom, report: report, scanner_name: "trivy",
                   scanner_version: identity.fetch("Version"), database_version: database_revision(identity),
                   scanned_at: Time.current)
        end
      rescue KeyError => e
        raise ProviderError, "scanner identity is incomplete: #{e.key}"
      end

      def current_database_version
        command([ "trivy", "image", "--quiet", "--download-db-only" ])
        database_revision(json_command([ "trivy", "version", "--format", "json" ]))
      rescue KeyError => e
        raise ProviderError, "scanner identity is incomplete: #{e.key}"
      end

      private

      def json_command(argv)
        output, status = @runner.call(argv)
        raise ProviderError, "#{argv.first} scanner command failed" unless status.to_i.zero?
        JSON.parse(output)
      rescue JSON::ParserError
        raise ProviderError, "#{argv.first} scanner returned invalid JSON"
      end

      def command(argv)
        _output, status = @runner.call(argv)
        raise ProviderError, "#{argv.first} scanner command failed" unless status.to_i.zero?
      end

      def database_revision(identity)
        db = Hash(identity["VulnerabilityDB"] || identity["VulnerabilityDBInfo"])
        db["UpdatedAt"] || db["DownloadedAt"] || db["Version"] || raise(DatabaseUnavailable, "scanner database version is unavailable")
      end

      def run(argv)
        capture = ProcessRunner.new(env: ENV.slice("PATH", "HOME", "TRIVY_CACHE_DIR").compact,
                                    command: argv, mounts: ProcessRunner.probe_mounts, network: "prepare",
                                    timeout: TIMEOUT, unsetenv_others: true).capture(limit: OUTPUT_LIMIT)
        result = capture.result
        [ capture.stdout.to_s, result.timed_out? ? 124 : (result.success? ? 0 : 1) ]
      end
    end
  end
end
