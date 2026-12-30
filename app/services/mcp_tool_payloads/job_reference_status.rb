module McpToolPayloads
  # A chat or dependency can reference Jobs outside the viewer's scope.
  # Only add closure outcomes for visible references, at tool execution time.
  module JobReferenceStatus
    def self.add!(rows, context:)
      closed = rows.compact.select { |row| row[:id] && row[:state] == "closed" }
      return if closed.empty?

      scope = Job.visible_to(context.user).where(id: closed.pluck(:id))
      scope = scope.where(id: context.allowed_job_ids) if context.allowed_job_ids
      reasons = scope.where(state: "closed").pluck(:id, :closure_reason).to_h
      closed.each do |row|
        row[:work_status] = App::WorkStatus.classify("closed", reasons[row[:id]]) if reasons.key?(row[:id])
      end
    end
  end
end
