/-!
# A mirror never answers "not found" for content it merely could not read (F221)

`RepositoryContent::Reader#through_chain` asks the providers that serve a
repository, replicas (the git mirror) before upstreams (GitHub). The first
answer wins. `NotFound` is final: it stops the chain. `Unavailable`,
`Unsupported` and `UnknownRevision` fall through to the next provider, as
does any other error. If nobody answers, the last error stands.

That core behavior is proved for arbitrary provider lists by
`SyrusModel.RepositoryContentChain`; this plugin model relies on that theorem
and models the mirror-specific premise that its own `NotFound` is truthful.

So a replica's `NotFound` must mean the commit is known and really lacks the
path. The mirror service (Go, `plugins/git_mirror/container`) checks the
commit first (`revisionRepo`, `unknown_revision` when it is not fetched), and
`GitMirror::Client#raise_for` maps only its `not_found` code to
`ContentNotFound`. `Store#Read` and `#Tree` report a failing `git ls-tree` as
`ErrUnavailable`. `Store#Children` reported *any* `ls-tree` failure (a
timeout, a missing object) as `ErrNotFound` (`childrenBefore`), so a listing
the mirror could not read stopped the chain with a false "no such directory".
It now checks the path as `Read` does.

Proved: when the chain answers `NotFound`, the path is really absent at that
commit, for any mirror state and any upstream that answers truthfully or not
at all (`chain_not_found_is_true`). Before the fix it was not
(`before_false_not_found`).
-/

namespace GitMirrorModel
namespace ContentChain

inductive Answer where
  | answered | notFound | unavailable | unknownRevision | unsupported
  deriving DecidableEq, Repr

/-- `through_chain`: the first provider that answers, or says `NotFound`,
decides; the others fall through. Nobody answering is `Unavailable`. -/
def chain : List Answer → Answer
  | [] => .unavailable
  | .answered :: _ => .answered
  | .notFound :: _ => .notFound
  | _ :: rest => match chain rest with
    | .answered => .answered
    | .notFound => .notFound
    | other => other

/-- The path at the commit, as it really is. -/
inductive Truth where | present | absent deriving DecidableEq, Repr

/-- What the mirror holds: the commit not fetched yet, the commit with the
path as it is, or the commit with a tree it cannot read (missing object,
timeout). -/
inductive MirrorState where | unknownCommit | readable | unreadable deriving DecidableEq, Repr

/-- `Store#Children` (and `#Read`) now, through `Client#raise_for`. -/
def mirror (m : MirrorState) (t : Truth) : Answer :=
  match m with
  | .unknownCommit => .unknownRevision
  | .unreadable => .unavailable
  | .readable => if t = .present then .answered else .notFound

/-- `Store#Children` before: any failing `ls-tree` was `ErrNotFound`. -/
def childrenBefore (m : MirrorState) (t : Truth) : Answer :=
  match m with
  | .unknownCommit => .unknownRevision
  | .unreadable => .notFound
  | .readable => if t = .present then .answered else .notFound

/-- The upstream answers truthfully, or not at all (rate limit, outage). -/
def upstream (up : Bool) (t : Truth) : Answer :=
  if up then (if t = .present then .answered else .notFound) else .unavailable

def states : List MirrorState := [.unknownCommit, .readable, .unreadable]
def truths : List Truth := [.present, .absent]

/-- The chain's "not found" is true, for every mirror state, truth and
upstream. -/
theorem chain_not_found_is_true :
    states.all (fun m => truths.all fun t => [true, false].all fun up =>
      chain [mirror m t, upstream up t] != .notFound || t == .absent) = true := by
  decide

/-- And the chain answers whenever the content exists and someone can read
it. -/
theorem chain_answers_when_someone_can :
    states.all (fun m => [true, false].all fun up =>
      (m != .readable && !up) || chain [mirror m .present, upstream up .present] == .answered) = true := by
  decide

/-- F221: an unreadable tree at the mirror stopped the chain with "not
found" although the directory exists and GitHub could have said so. -/
theorem before_false_not_found :
    chain [childrenBefore .unreadable .present, upstream true .present] = .notFound := by
  decide

end ContentChain
end GitMirrorModel
