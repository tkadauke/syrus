/-!
# GitHub's "Not Found" is a missing file only when the commit is reachable (F223)

Core: `GithubClient#file_bytes_at`. The `github_host` plugin's
`GithubHostModel/FileAnswer.lean` adds its provider's translation.

`GithubHost::ContentProvider#read` asks `GithubClient#file_bytes_at`, whose
`nil` becomes `ContentNotFound` (final for the repository content chain),
and whose `Octokit::NotFound` becomes `ContentUnknownRevision` (falls
through). GitHub answers the contents API with 404:

- "No commit found for the ref ..." for an unknown ref;
- a plain "Not Found" for a path the commit lacks, *and* for a repository
  the credentials cannot see (an app installation that lost access).

`file_bytes_at` returned `nil` for every plain "Not Found"
(`answerBefore`), so an unreachable repository read as one without the
file: its `.syrus.yml` "missing", say. It now confirms the commit
(`commit_tree_sha`, which raises when it cannot be reached) before answering
"missing" (`answer`).

Proved: the provider says `NotFound` only when the path is really absent
from a reachable commit (`not_found_is_true`), which is the "truthful
upstream" `GitMirrorModel.ContentChain` assumes. Before, it did not
(`before_unreachable_reads_missing`).
-/

namespace SyrusModel
namespace GithubFileAnswer

/-- What GitHub can see. -/
inductive Repo where | reachable | unreachable | unknownCommit deriving DecidableEq, Repr

inductive Truth where | present | absent deriving DecidableEq, Repr

inductive Answer where | blob | notFound | fallThrough deriving DecidableEq, Repr

/-- The contents API's response: the file, a plain 404, or "No commit found". -/
inductive Contents where | file | plain404 | noCommit deriving DecidableEq, Repr

def contents (r : Repo) (t : Truth) : Contents :=
  match r with
  | .reachable => if t = .present then .file else .plain404
  | .unreachable => .plain404
  | .unknownCommit => .noCommit

/-- `commit_tree_sha` succeeds exactly for a reachable commit. -/
def commitReachable (r : Repo) : Bool := r == .reachable

/-- `file_bytes_at` and the provider's translation, now. -/
def answer (r : Repo) (t : Truth) : Answer :=
  match contents r t with
  | .file => .blob
  | .noCommit => .fallThrough
  | .plain404 => if commitReachable r then .notFound else .fallThrough

/-- Before: every plain 404 was a missing file. -/
def answerBefore (r : Repo) (t : Truth) : Answer :=
  match contents r t with
  | .file => .blob
  | .noCommit => .fallThrough
  | .plain404 => .notFound

def repos : List Repo := [.reachable, .unreachable, .unknownCommit]
def truths : List Truth := [.present, .absent]

theorem not_found_is_true :
    repos.all (fun r => truths.all fun t => answer r t != .notFound || (r == .reachable && t == .absent)) = true := by
  decide

theorem still_answers_reachable_files :
    truths.all (fun t => answer .reachable t == if t = .present then .blob else .notFound) = true := by
  decide

theorem before_unreachable_reads_missing : answerBefore .unreachable .present = .notFound := by decide

end GithubFileAnswer
end SyrusModel
