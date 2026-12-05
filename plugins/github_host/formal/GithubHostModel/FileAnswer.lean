import SyrusModel.GithubFileAnswer

/-!
# The GitHub content provider's "not found" is true (F223)

`GithubHost::ContentProvider#read` turns `GithubClient#file_bytes_at`'s `nil`
into `ContentNotFound` (final for the repository content chain) and its
`Octokit::NotFound` into `ContentUnknownRevision` (`#translate`; falls
through). The client's decision is the core model
`SyrusModel.GithubFileAnswer`; this is the provider on top of it, and the
"truthful upstream" `GitMirrorModel.ContentChain` assumes.
-/

namespace GithubHostModel
namespace FileAnswer

open SyrusModel.GithubFileAnswer

/-- The repository content chain's view of the provider's answer. -/
inductive ChainAnswer where | answered | notFound | fallsThrough deriving DecidableEq, Repr

/-- `ContentProvider#read` over the client's answer. -/
def provider (a : Answer) : ChainAnswer :=
  match a with
  | .blob => .answered
  | .notFound => .notFound
  | .fallThrough => .fallsThrough

theorem provider_not_found_is_true :
    repos.all (fun r => truths.all fun t =>
      provider (answer r t) != .notFound || (r == .reachable && t == .absent)) = true := by
  decide

theorem provider_before_unreachable_reads_missing :
    provider (answerBefore .unreachable .present) = .notFound := by
  decide

end FileAnswer
end GithubHostModel
