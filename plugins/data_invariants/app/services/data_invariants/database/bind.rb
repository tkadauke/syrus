module DataInvariants
  class Database
    class Bind < Data.define(:type, :value)
      TYPES = {
        integer: [ Integer, 20 ], text: [ String, 25 ], boolean: [ [ TrueClass, FalseClass ], 16 ],
        decimal: [ BigDecimal, 1700 ], date: [ Date, 1082 ], timestamp: [ Time, 1184 ]
      }.freeze

      def initialize(type:, value:)
        expected = TYPES.fetch(type) { raise Rejected }.first
        raise Rejected unless value.nil? || Array(expected).any? { |kind| value.instance_of?(kind) }

        raise Rejected if String === value && value.include?("\0")

        value = value.getutc if Time === value
        super(type: type, value: value&.dup&.freeze)
      end

      def pg_param
        { type: TYPES.fetch(type).last, value: Time === value ? value.iso8601(6) : value&.to_s }
      end
    end
  end
end
