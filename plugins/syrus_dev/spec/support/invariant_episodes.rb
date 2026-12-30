module InvariantEpisodes
  def record_retry_storm(now: Time.current)
    storm = Invariants::Violation.new(
      invariant: "retry_storms", severity: "critical", subject_type: "Job", subject_id: 5,
      message_params: { job: "JOB-5", step: "implement", count: 4, window_minutes: 30, classification: "deterministic" },
      details: { failures: 4 }, affected_ids: { job_ids: [ 5 ] }
    )
    record_evaluation(storm.invariant, now - 1.hour, [ storm ])
    record_evaluation(storm.invariant, now, [ storm ])
  end

  def record_resolved_slot(now: Time.current)
    slot = Invariants::Violation.new(
      invariant: "slot_holders", severity: "warning", subject_type: "Epic", subject_id: 11,
      message_params: { unit: "WorkUnit 3", slot: "landing", repository: "o/r", reason: "cancelled" }, details: {}
    )
    record_evaluation(slot.invariant, now - 3.hours, [ slot ])
    record_evaluation(slot.invariant, now - 2.hours, [])
  end

  def record_evaluation(key, at, violations)
    result = Invariants::Report::Result.new(invariant: Invariants.fetch(key), options: {}, violations:, error: nil, duration_ms: 0)
    Invariants::Recorder.record!(Invariants::Report.new(evaluated_at: at, scope: Invariants::Scope.all, results: [ result ]))
  end
end
