module Incidents
  # The browser discards unselected columns. Validate every selected observation
  # independently before taking the incident lock. Times are UTC milliseconds.
  class GraphImport
    MAX_SAFE_INTEGER = (2**53) - 1

    def parse(payload)
      invalid! unless payload.is_a?(Hash) && %w[line step].include?(payload["plot"]) && !payload["sample"]
      unit = text(payload["unit"], 32)
      lines = payload["series"]
      invalid! unless lines.is_a?(Array) && lines.size.between?(1, 6)

      series = lines.map { |line| parse_series(line, unit) }
      invalid! unless series.map { |line| line[:name].downcase }.uniq.size == series.size
      invalid! if series.flat_map { |line| line[:points].map(&:first) }.uniq.size > 2000

      { title: text(payload["title"], 200), caption: text(payload["caption"], 4000),
        source: text(payload["source"], 300), plot: payload["plot"], unit: unit, series: series }
    end

    private

    def parse_series(line, unit)
      invalid! unless line.is_a?(Hash) && text(line["unit"], 32) == unit
      points = line["points"]
      invalid! unless points.is_a?(Array) && points.size.between?(1, 2000)
      observations = points.map do |point|
        invalid! unless point.is_a?(Array) && point.size == 2
        time, value = point
        invalid! unless time.is_a?(Integer) && time.between?(-30_610_224_000_000, 253_402_300_799_999)
        [ time, observation(value) ]
      end
      invalid! unless observations.any? { |_, value| !value.nil? } && observations.map(&:first).uniq.size == points.size

      { name: text(line["name"], 100), unit: unit, points: observations.sort_by(&:first) }
    end

    def observation(value)
      return if value.nil?

      invalid! unless value.is_a?(Numeric) && value.finite? && value.abs <= MAX_SAFE_INTEGER
      number = value.to_f
      invalid! if number.zero? && !value.zero?

      value.is_a?(Integer) ? value : number
    end

    def text(value, limit)
      invalid! unless value.is_a?(String) && value.present? && value.length <= limit && !value.include?("\0")

      SharedText.redact(value.strip)
    end

    def invalid! = raise Decisions::Invalid
  end
end
