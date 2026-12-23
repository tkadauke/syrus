module Monitors
  # Collects the refusals of one validation pass, each at the path of the
  # definition it is about.
  class Report
    attr_reader :refusals

    def initialize = @refusals = []

    def add(code, path, **fields)
      @refusals << Refusal.new(code, path: path, **fields)
      nil
    end

    def clean? = @refusals.empty?
  end
end
