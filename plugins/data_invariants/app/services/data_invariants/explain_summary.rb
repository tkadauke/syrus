module DataInvariants
  class ExplainSummary
    def initialize
      @rows = @bytes = @scans = @indexes = 0
      @recognized = false
    end

    def any? = @rows.positive?

    def add(row)
      return false if @rows >= 100 || row.values.any? { |value| String === value && value.bytesize > 65_536 - @bytes }
      bytes = row.to_json.bytesize
      return false if @bytes + bytes > 65_536

      @bytes += bytes

      @rows += 1
      if row.key?("QUERY PLAN")
        line = row.fetch("QUERY PLAN").to_s
        @recognized ||= line.include?("(cost=")
        @scans += 1 if line.match?(/\A\s*(?:->\s*)?(?:Parallel )?Seq Scan on /)
        @indexes += 1 if line.match?(/\A\s*(?:->\s*)?(?:Parallel |Bitmap )?Index (?:Only )?Scan /)
      elsif row.key?("type") && row.key?("key")
        @recognized = true
        @scans += 1 if row["type"] == "ALL"
        @indexes += 1 if row["key"].present?
      end
      true
    end

    def summary
      { rows: @rows, bytes: @bytes, full_scans: @scans, index_scans: @indexes }
    end

    def warnings
      return [ :check_adapter_explain_support ] unless @recognized
      return [] if @scans.zero?

      [ :review_full_scan_filters, :check_indexes_on_filter_and_order_columns ]
    end
  end
end
