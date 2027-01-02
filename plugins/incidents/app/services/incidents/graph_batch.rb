module Incidents
  # Fetch bounded, incident-visible media before acquiring the publication lock.
  # Recheck its binding under that lock, including when a request is retried.
  class GraphBatch
    DATA = %w[series add replace append].freeze

    attr_reader :appended

    def initialize(fields, incident, agent)
      @appended = 0
      @fields = fields
      return unless fields.key?("media_id")

      @media = Media.new(incident.display_id, agent:)
      @upload = @media.find(fields["media_id"])
      @blob = @upload.file.blob
      raise Decisions::Invalid unless @blob && @blob.byte_size <= 500_000 && @blob.filename.extension.downcase == "json"

      data = JSON.parse(@blob.download, decimal_class: BigDecimal)
      raise Decisions::Invalid unless data.is_a?(Hash) && data.any? && (data.keys - DATA).empty? && (fields.keys & DATA).empty?

      @fields = fields.merge(data)
    rescue JSON::ParserError, ActiveStorage::FileNotFoundError, ActiveStorage::IntegrityError
      raise Decisions::Invalid
    end

    def verify!
      raise Decisions::Forbidden if @media && @media.find(@upload.id).file.blob != @blob
    end

    def build(head)
      base = head ? head.snapshot.slice(*Graphs::CONTENT) : {}
      attributes = base.merge(@fields)
      raise Decisions::Invalid if (@fields.keys & (DATA + Graphs::CONTENT)).empty?

      if @fields.key?("series")
        raise Decisions::Invalid if (@fields.keys & DATA).size > 1
      else
        raise Decisions::Invalid unless head && attributes["unit"] == base["unit"]

        attributes["series"] = merge(head.series.deep_dup, attributes["unit"])
      end
      GraphImport.new.parse(attributes).deep_stringify_keys
    end

    private

    def merge(lines, unit)
      known = lines.index_by { |line| line["name"] }
      changed = Set.new
      %w[replace append add].each do |operation|
        next unless @fields.key?(operation)

        batch = @fields[operation]
        raise Decisions::Invalid unless batch.is_a?(Array) && batch.size.between?(1, 6)
        batch.each do |line|
          raise Decisions::Invalid unless line.is_a?(Hash) && line["unit"] == unit && changed.add?(line["name"])
          existing = known[line["name"]]
          if operation == "add"
            raise Decisions::Conflict if existing
            lines << line
          else
            raise Decisions::Conflict unless existing
            existing["points"] = operation == "replace" ? line["points"] : append(existing["points"], line["points"])
          end
        end
      end
      lines
    end

    def append(points, incoming)
      raise Decisions::Invalid unless incoming.is_a?(Array) && incoming.size.between?(1, 2000)

      previous = points.to_h
      seen = Set.new
      additions = incoming.reject do |point|
        raise Decisions::Invalid unless point.is_a?(Array) && point.size == 2 && point.first.is_a?(Integer) && seen.add?(point.first)
        next false if point.first > points.last.first

        raise Decisions::Conflict unless previous.key?(point.first) && previous[point.first] == point.last
        true
      end
      raise Decisions::Conflict if additions.empty?
      @appended += additions.size
      points + additions
    end
  end
end
