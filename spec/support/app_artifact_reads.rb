module AppArtifactReads
  def expect_bounded_artifact_reads(job)
    measure = lambda do
      queries = capture_sql { yield payload_for(job.reload) }
      queries.grep(/(?:FROM|JOIN) ["`]?workflow_artifact_values\b/i)
    end

    # Keep unrelated per-workflow work constant. Only the number of workflows
    # contributing artifacts to the panels grows between requests.
    earlier = 4.times.map do |index|
      job.workflows.create!(trigger_kind: "retry", state: "failed", created_at: (index + 1).days.ago)
    end
    small = measure.call
    earlier.each { |workflow| workflow.update!(artifacts: { "summary" => "Earlier attempt" }) }
    large = measure.call
    expect(large.size).to be <= small.size
    # A second bulk load for another panel would be constant-cost too.
    [ small, large ].each do |reads|
      expect(reads.grep(/workflow_id.* IN \(/i).size).to be <= 1
    end
    expect(small + large).to all(match(/WHERE/i))
  end
end
