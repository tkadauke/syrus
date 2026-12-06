import SyrusModel.IssueIngestion

/-!
# One Job per Linear issue, even when polls overlap (F234)

`InputSources::Linear#ingest` checks for a Job with the issue's id
(`existing_job_for_issue`) and creates one if there is none. Polls of one
source are kept apart only by `PollInputSourceJob`'s `limits_concurrency`,
whose semaphore expires, and `jobs (input_source_id, external_ref)` is not
unique; a poll whose check ran before another poll's insert created a
second Job for the same issue. Both creation paths (a plain issue and a
child of an Epic) now go through `create_issue_job_once`, which re-checks
under the repository row lock before creating.

This is the shape of the GitHub poll's ingestion (F224), modelled in the
core `SyrusModel.IssueIngestion`: a check, then a create that either trusts
the check (`locked := false`) or re-checks the live count under the lock
(`locked := true`). The Linear check runs just before its insert rather than
at the start of the poll, which narrows the window but does not close it;
the core model's every-interleaving results apply unchanged.
-/

namespace LinearSourceModel
namespace LinearIngestion

open SyrusModel.IssueIngestion

theorem linear_at_most_one_job :
    interleavings.all (fun es => (run true init es).jobs ≤ 1) = true := at_most_one_job

theorem linear_issue_gets_a_job :
    interleavings.all (fun es => (run true init es).jobs = 1) = true := issue_gets_a_job

theorem linear_before_duplicates :
    interleavings.any (fun es => (run false init es).jobs = 2) = true := before_duplicates

end LinearIngestion
end LinearSourceModel
