class TimeParameter
  def self.parse(value)
    return value if value.respond_to?(:iso8601)
    return nil if value.blank?

    Time.iso8601(value.to_s)
  rescue ArgumentError
    nil
  end
end
