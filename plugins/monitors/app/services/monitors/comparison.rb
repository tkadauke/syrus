module Monitors
  # What an assertion accepts, as a value the rule service can compare. The
  # classifier asks whether the new comparison accepts anything the old one
  # rejected; that is the meaning of "relaxed". There is deliberately no
  # regular-expression comparison.
  module Comparison
    OPERATORS = {
      "equals" => ->(value) { Equals.new(value) },
      "not_equals" => ->(value) { NotEquals.new(value) },
      "contains" => ->(value) { Contains.new(value) },
      "exists" => ->(_value) { Exists.new },
      "missing" => ->(_value) { Missing.new },
      "in_range" => ->(value) { Interval.new(:value, value[0], true, value[1], true) },
      "number_equals" => ->(value) { Interval.new(:value, value, true, value, true) },
      "number_at_least" => ->(value) { Interval.new(:value, value, true, Float::INFINITY, false) },
      "number_greater_than" => ->(value) { Interval.new(:value, value, false, Float::INFINITY, false) },
      "number_at_most" => ->(value) { Interval.new(:value, -Float::INFINITY, false, value, true) },
      "number_less_than" => ->(value) { Interval.new(:value, -Float::INFINITY, false, value, false) },
      "length_equals" => ->(value) { Interval.new(:length, value, true, value, true) },
      "length_at_least" => ->(value) { Interval.new(:length, value, true, Float::INFINITY, false) },
      "length_greater_than" => ->(value) { Interval.new(:length, value, false, Float::INFINITY, false) },
      "length_at_most" => ->(value) { Interval.new(:length, -Float::INFINITY, false, value, true) },
      "length_less_than" => ->(value) { Interval.new(:length, -Float::INFINITY, false, value, false) }
    }.freeze

    # Operators a person might reach for that are refused on purpose.
    REGEX_OPERATORS = %w[matches not_matches regex regexp match pattern].freeze

    # How each operator expects its value: :none, :any, :string, :number, :range.
    VALUE_KINDS = {
      "equals" => :scalar, "not_equals" => :scalar, "contains" => :scalar_or_string,
      "exists" => :none, "missing" => :none, "in_range" => :range,
      "number_equals" => :number, "number_at_least" => :number, "number_greater_than" => :number,
      "number_at_most" => :number, "number_less_than" => :number,
      "length_equals" => :count, "length_at_least" => :count, "length_greater_than" => :count,
      "length_at_most" => :count, "length_less_than" => :count
    }.freeze

    def self.known_operator?(operator) = OPERATORS.key?(operator.to_s)

    def self.build(operator, value) = OPERATORS.fetch(operator.to_s).call(value)

    # True when `new_comparison` accepts something `old_comparison` rejected.
    def self.relaxed?(old_comparison, new_comparison)
      !new_comparison.subset_of?(old_comparison)
    end

    def self.value_valid?(operator, value)
      case VALUE_KINDS.fetch(operator.to_s)
      when :none then value.nil?
      when :scalar then scalar?(value) || value.is_a?(Hash) || value.is_a?(Array)
      when :scalar_or_string then scalar?(value) && !value.nil?
      when :number then value.is_a?(Numeric)
      when :count then value.is_a?(Integer) && value >= 0
      when :range then value.is_a?(Array) && value.size == 2 && value.all?(Numeric) && value[0] <= value[1]
      end
    end

    def self.scalar?(value) = value.nil? || value == true || value == false || value.is_a?(Numeric) || value.is_a?(String)

    # `a.subset_of?(b)` asks `b` whether it covers `a`, so every comparison
    # states only what it covers. `covers_<kind>?(x)` means "everything x
    # accepts, this accepts too". A new comparison adds its own cases.
    class Base
      def covers_equals?(_other) = false
      def covers_not_equals?(_other) = false
      def covers_contains?(_other) = false
      def covers_exists?(_other) = false
      def covers_missing?(_other) = false
      def covers_interval?(_other) = false
    end

    class Equals < Base
      attr_reader :value

      def initialize(value) = @value = value
      def subset_of?(other) = other.covers_equals?(self)
      def covers_equals?(other) = other.value == value
    end

    # Requires the path to hold a value that differs.
    class NotEquals < Base
      attr_reader :value

      def initialize(value) = @value = value
      def subset_of?(other) = other.covers_not_equals?(self)
      def covers_not_equals?(other) = other.value == value
      def covers_equals?(other) = other.value != value
    end

    class Contains < Base
      attr_reader :value

      def initialize(value) = @value = value
      def subset_of?(other) = other.covers_contains?(self)

      # Containing a longer string implies containing a shorter one inside it.
      def covers_contains?(other)
        other.value == value || (value.is_a?(String) && other.value.is_a?(String) && other.value.include?(value))
      end

      def covers_equals?(other)
        return other.value.include?(value) if other.value.is_a?(Array) || (other.value.is_a?(String) && value.is_a?(String))

        false
      end
    end

    # Accepts any value that is present.
    class Exists < Base
      def subset_of?(other) = other.covers_exists?(self)
      def covers_exists?(_other) = true
      def covers_equals?(_other) = true
      def covers_not_equals?(_other) = false
      def covers_contains?(_other) = true
      def covers_interval?(_other) = true
    end

    class Missing < Base
      def subset_of?(other) = other.covers_missing?(self)
      def covers_missing?(_other) = true
    end

    # A numeric interval over a value or over a length. A present value is
    # needed to be in an interval, so an interval is inside "exists".
    class Interval < Base
      attr_reader :dimension, :low, :low_inclusive, :high, :high_inclusive

      def initialize(dimension, low, low_inclusive, high, high_inclusive)
        @dimension = dimension
        @low = low
        @low_inclusive = low_inclusive
        @high = high
        @high_inclusive = high_inclusive
      end

      def subset_of?(other) = other.covers_interval?(self)

      def covers_interval?(other)
        return false unless other.dimension == dimension

        low_covered = low < other.low || (low == other.low && (low_inclusive || !other.low_inclusive))
        high_covered = high > other.high || (high == other.high && (high_inclusive || !other.high_inclusive))
        low_covered && high_covered
      end

      def covers_equals?(other) = dimension == :value && other.value.is_a?(Numeric) && include?(other.value)

      def include?(number)
        above = number > low || (number == low && low_inclusive)
        below = number < high || (number == high && high_inclusive)
        above && below
      end
    end
  end
end
