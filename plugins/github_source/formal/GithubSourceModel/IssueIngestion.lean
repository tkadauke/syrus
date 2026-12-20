import SyrusModel.IssueIngestion

/-!
# One Job per labelled issue, even when polls overlap

`InputSources::Github` snapshots existing Jobs before ingestion. The surviving
create path re-checks under the repository row lock, so overlapping polls can
create at most one Job for an issue. The model covers every interleaving of two
polls; `before_duplicates` retains the unlocked counterexample.
-/

namespace GithubSourceModel
namespace IssueIngestion

open SyrusModel.IssueIngestion

theorem github_at_most_one_job :
    interleavings.all (fun es => (run true init es).jobs ≤ 1) = true := at_most_one_job

theorem github_issue_gets_a_job :
    interleavings.all (fun es => (run true init es).jobs = 1) = true := issue_gets_a_job

theorem github_before_duplicates :
    interleavings.any (fun es => (run false init es).jobs = 2) = true := before_duplicates

end IssueIngestion
end GithubSourceModel
