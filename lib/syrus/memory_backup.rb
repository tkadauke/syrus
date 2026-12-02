require "digest"
require "json"
require "tempfile"

module Syrus
  # Provider-neutral, streaming interchange for one user's durable memories.
  # This is deliberately unrelated to Local Backups, which restores an entire
  # Syrus installation and its databases and objects.
  module MemoryBackup
    FORMAT = "syrus.memory-backup"
    VERSION = 1
    DEFAULT_MAX_RECORDS = 100_000
    DEFAULT_MAX_BYTES = 256.megabytes
    CONFLICT_POLICIES = %i[skip overwrite fail].freeze
    REQUIRED_RECORD_FIELDS = %w[portable_id kind scope repository content visibility confidence created_at updated_at provenance].freeze

    Error = Class.new(StandardError)
    UnsupportedVersion = Class.new(Error)
    InvalidBackup = Class.new(Error)
    LimitExceeded = Class.new(Error)

    Result = Data.define(:valid, :format, :version, :record_count, :byte_count, :checksum, :error) do
      def valid? = valid
    end

    ImportResult = Data.define(:dry_run, :created, :skipped, :conflicted, :transformed, :failed) do
      def success? = failed.empty? && conflicted.empty?
      def counts
        { created: created.size, skipped: skipped.size, conflicted: conflicted.size,
          transformed: transformed.size, failed: failed.size }
      end
    end

    class Writer
      def initialize(output, max_records: DEFAULT_MAX_RECORDS, max_bytes: DEFAULT_MAX_BYTES, clock: Time)
        @output = output
        @max_records = max_records
        @max_bytes = max_bytes
        @clock = clock
        @digest = Digest::SHA256.new
        @record_count = 0
        @record_bytes = 0
      end

      def write(records)
        emit(format: FORMAT, version: VERSION, created_at: @clock.current.iso8601(6))
        records.each { |record| write_record(record) }
        checksum = @digest.hexdigest
        emit(type: "footer", record_count: @record_count, records_bytes: @record_bytes,
          checksum: { algorithm: "sha256", value: checksum })
        Result.new(valid: true, format: FORMAT, version: VERSION, record_count: @record_count,
          byte_count: @record_bytes, checksum:, error: nil)
      end

      private

      def write_record(record)
        RecordValidator.call(record)
        raise LimitExceeded, "backup exceeds #{@max_records} records" if @record_count >= @max_records

        line = JSON.generate(type: "record", record:) << "\n"
        raise LimitExceeded, "backup exceeds #{@max_bytes} record bytes" if @record_bytes + line.bytesize > @max_bytes

        @output.write(line)
        @digest.update(line)
        @record_count += 1
        @record_bytes += line.bytesize
      end

      def emit(value) = @output.write(JSON.generate(value) << "\n")
    end

    class Reader
      attr_reader :records

      def initialize(source, max_records: DEFAULT_MAX_RECORDS, max_bytes: DEFAULT_MAX_BYTES)
        @source = source
        @max_records = max_records
        @max_bytes = max_bytes
      end

      def validate
        @records = Tempfile.new([ "syrus-memory-backup", ".jsonl" ], binmode: true)
        digest = Digest::SHA256.new
        header = parse_line(read_line("header"), "header")
        validate_header(header)
        count = bytes = 0
        footer = nil

        while (line = next_line)
          object = parse_line(line, "entry")
          if object["type"] == "footer"
            footer = object
            break
          end

          raise InvalidBackup, "expected record entry" unless object["type"] == "record"
          RecordValidator.call(object["record"])
          count += 1
          bytes += line.bytesize
          raise LimitExceeded, "backup exceeds #{@max_records} records" if count > @max_records
          raise LimitExceeded, "backup exceeds #{@max_bytes} record bytes" if bytes > @max_bytes
          digest.update(line)
          @records.write(JSON.generate(object.fetch("record")) << "\n")
        end

        raise InvalidBackup, "missing footer" unless footer
        raise InvalidBackup, "data follows footer" if next_line
        validate_footer(footer, count:, bytes:, checksum: digest.hexdigest)
        @records.rewind
        Result.new(valid: true, format: FORMAT, version: VERSION, record_count: count,
          byte_count: bytes, checksum: digest.hexdigest, error: nil)
      rescue Error, JSON::ParserError => error
        close
        raise error.is_a?(Error) ? error : InvalidBackup.new(error.message)
      end

      def each_record
        return enum_for(__method__) unless block_given?

        @records.each_line { |line| yield JSON.parse(line) }
      end

      def close
        @records&.close!
        @records = nil
      end

      private

      def read_line(label) = next_line || raise(InvalidBackup, "missing #{label}")

      def next_line
        line = @source.gets(@max_bytes + 1)
        raise LimitExceeded, "backup contains a line larger than #{@max_bytes} bytes" if line&.bytesize.to_i > @max_bytes
        raise InvalidBackup, "unterminated JSONL entry" if line && !line.end_with?("\n") && !@source.eof?
        line
      end
      def parse_line(line, label) = JSON.parse(line).tap { |value| raise InvalidBackup, "#{label} must be an object" unless value.is_a?(Hash) }

      def validate_header(header)
        raise InvalidBackup, "not a #{FORMAT} stream" unless header["format"] == FORMAT
        raise UnsupportedVersion, "unsupported memory backup version #{header['version'].inspect}" unless header["version"] == VERSION
        Time.iso8601(header.fetch("created_at"))
      rescue KeyError, ArgumentError => error
        raise InvalidBackup, "invalid header: #{error.message}"
      end

      def validate_footer(footer, count:, bytes:, checksum:)
        expected = footer.fetch("checksum")
        valid = footer["record_count"] == count && footer["records_bytes"] == bytes &&
          expected["algorithm"] == "sha256" && secure_equal?(expected["value"], checksum)
        raise InvalidBackup, "footer count, size, or checksum mismatch" unless valid
      rescue KeyError, TypeError
        raise InvalidBackup, "malformed footer"
      end

      def secure_equal?(left, right)
        left.is_a?(String) && left.bytesize == right.bytesize && ActiveSupport::SecurityUtils.secure_compare(left, right)
      end
    end

    module RecordValidator
      module_function

      def call(record)
        raise InvalidBackup, "record must be an object" unless record.is_a?(Hash)
        normalized = record.stringify_keys
        missing = REQUIRED_RECORD_FIELDS.reject { |field| normalized.key?(field) }
        raise InvalidBackup, "record missing #{missing.join(', ')}" if missing.any?
        raise InvalidBackup, "portable_id must be a UUID" unless normalized["portable_id"].to_s.match?(/\A[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i)
        %w[kind scope content visibility].each do |field|
          raise InvalidBackup, "#{field} must be a non-empty string" unless normalized[field].is_a?(String) && normalized[field].present?
        end
        raise InvalidBackup, "repository must be null or an owner/name object" unless valid_repository?(normalized["repository"])
        raise InvalidBackup, "repository scope requires a repository reference" if normalized["scope"] == "repository" && normalized["repository"].nil?
        raise InvalidBackup, "non-repository scope cannot carry a repository reference" if normalized["scope"] != "repository" && normalized["repository"]
        raise InvalidBackup, "confidence must be null or between 0 and 1" unless normalized["confidence"].nil? ||
          (normalized["confidence"].is_a?(Numeric) && normalized["confidence"].between?(0, 1))
        %w[created_at updated_at].each { |field| Time.iso8601(normalized.fetch(field)) }
        raise InvalidBackup, "provenance must contain only provider and source_type strings" unless valid_provenance?(normalized["provenance"])
        raise InvalidBackup, "provider_metadata must be a namespaced object" unless valid_metadata?(normalized["provider_metadata"])
        true
      rescue ArgumentError => error
        raise InvalidBackup, "invalid record timestamp: #{error.message}"
      end

      def valid_repository?(value)
        value.nil? || (value.is_a?(Hash) && %w[owner name].all? { |key| value[key].is_a?(String) && value[key].present? })
      end

      def valid_metadata?(value)
        value.nil? || (value.is_a?(Hash) && value.all? { |namespace, metadata| namespace.to_s.include?(".") && metadata.is_a?(Hash) })
      end

      def valid_provenance?(value)
        value.is_a?(Hash) && (value.keys - %w[provider source_type]).empty? &&
          value.values.compact.all? { |item| item.is_a?(String) }
      end
    end
  end
end
