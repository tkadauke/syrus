# Recomputes derived runtime statistics outside the grader's landing slot.
# TestRun, TestCase, and TestIdentity rows are already durable before this is
# enqueued, so this work does not depend on the ephemeral grader workspace.
#
# Identities refreshed within RuntimeSummary::REFRESH_INTERVAL are skipped:
# see RuntimeSummary.identity_ids_due_for_refresh.
class RefreshTestRuntimeSummariesJob < Syrus::Host::PluginJob
  # Keep each UNION-backed history read small. Larger batches made otherwise
  # indexed queries monopolize MySQL for tens of seconds under load.
  BATCH_SIZE = 5

  plugin :test_insights

  def perform(test_identity_ids, grader_name)
    ids = TestInsights::RuntimeSummary.identity_ids_due_for_refresh(test_identity_ids, grader_name: grader_name)
    return if ids.empty?

    telemetry = {
      requested_identity_count: Array(test_identity_ids).compact.uniq.size,
      due_identity_count: ids.size,
      processed_identity_count: 0,
      processed_sample_count: 0,
      summary_count: 0,
      batch_count: 0,
      batch_size: BATCH_SIZE
    }

    Syrus::Host::PerformanceLogging.phase("test_insights.runtime_summary_refresh", telemetry) do
      ids.each_slice(BATCH_SIZE).with_index(1) do |batch, batch_number|
        # Another refresh job may have completed while this one waited or
        # processed an earlier batch. Rechecking here avoids repeating that
        # expensive history work with the stale due-list captured above.
        due_batch = TestInsights::RuntimeSummary.identity_ids_due_for_refresh(batch, grader_name: grader_name)
        next if due_batch.empty?

        batch_telemetry = { batch_number: batch_number, batch_size: due_batch.size }
        result = Syrus::Host::PerformanceLogging.phase("test_insights.runtime_summary_refresh.batch", batch_telemetry) do
          refresh_result = TestInsights::RuntimeSummary.refresh_many!(due_batch, grader_names: [ grader_name ])
          batch_telemetry.merge!(
            processed_identity_count: refresh_result.identity_count,
            processed_sample_count: refresh_result.sample_count,
            summary_count: refresh_result.summary_count
          )
          refresh_result
        end

        telemetry[:processed_identity_count] += result.identity_count
        telemetry[:processed_sample_count] += result.sample_count
        telemetry[:summary_count] += result.summary_count
        telemetry[:batch_count] += 1
      end
    end
  end
end
