/-!
# Verifying merge-train members after the integration branch is rebased

Mirrors `Steps::MergeTrainLand#member_landed?`, `#rebased_into_integration?`
and `.rewritten_counterpart` (app/services/steps/merge_train_land.rb).

`merge_train_build` records each member's integrated commits (LandedCommit).
`merge_train_rebase` later replays the whole integration branch onto a moved
base: every commit gets a new SHA. A clean replay keeps each commit's patch
id; a replay whose conflict `merge_train_agent_rebase` resolved changes the
patch but keeps the commit's identity (author, author date, message). The land
step originally verified a member by asking whether its *recorded* SHA is an
ancestor of what landed -- which, after a rebase, it never is.

The model: a commit is a SHA, an optional patch id (a blank diff has none) and
an optional identity; an integration is the list of commits the train put on
top of the moved base. `member_landed?` is a three-way case on git ancestry:

* `ancestor`      -> landed;
* `notAncestor`   -> landed iff a rewritten counterpart exists (patch id first,
                     identity as the fallback; only when this workflow rebased)
                     or the member's branch is patch-equivalent to the base;
* `indeterminate` -> landed iff the newest LandedCommit row was written during
                     this workflow ("recent build evidence") and this workflow
                     did not rebase after that build, or the branch is
                     patch-equivalent to the base.

What is proved:
* `before_rejects_rebased` -- SHA-only verification rejects every rebased member.
* `after_accepts_rebased` / `after_accepts_conflict_rebased` -- a member whose
  commit was replayed (cleanly, or with a conflict resolution that kept its
  identity) is recognised, given git can describe the commit (it has a patch
  id or an identity).
* `counterpart_none_iff` -- the counterpart search answers exactly when some
  candidate shares the recorded patch id or identity.
* `counterpart_prefers_patch` -- identity is never consulted when a patch match
  exists, so a clean rebase is still matched on content.
* `after_sound` -- no SHA, no patch and no identity match means not landed.
  The identity clause is new: `after_sound_counterexample` shows a candidate
  with a different patch accepted on identity alone. That is the intended
  design (identity stands in for a conflicted replay), at the trust level the
  build step already gives the agent's conflict resolution.
* `member_landed_sound_determinate` / `member_landed_sound_indeterminate` --
  with determinate ancestry the full decision is sound relative to sha /
  patch / identity / base patch-equivalence; with indeterminate ancestry it is
  sound when the build row is not recent, and -- `member_landed_sound_rebased`
  -- whenever the train was rebased. `member_landed_requires_row`: no
  LandedCommit row is never landed.

Finding, fixed (`indeterminate_build_evidence_counterexample`, against
`memberLandedBefore`): the indeterminate branch trusted a LandedCommit row
written by this workflow's *build* without looking at the integration that
actually landed. When `merge_train_rebase` /
`merge_train_agent_rebase` ran in between and the replay dropped the member's
commit (e.g. the agent resolved a conflict with `git rebase --skip`, which
`verify_rebase_complete!` does not detect), and the land Run cannot read the
pre-rebase commit (a fresh worker never had it), the member was closed as
merged though nothing of it reached the base. `trust_recent_build_evidence?`
now refuses once the train was rebased.
-/

namespace SyrusModel
namespace RebasedMembers

structure Commit where
  sha : Nat
  patch : Option Nat
  ident : Option Nat
  deriving DecidableEq, Repr

/-- A clean rebase: new SHAs (offset), same patches and identities. -/
def rebase (offset : Nat) (cs : List Commit) : List Commit :=
  cs.map fun c => { c with sha := c.sha + offset }

/-- A conflicted replay of one commit: new SHA, new patch (the resolution is
    folded in), same identity. -/
def conflictReplay (offset newPatch : Nat) (c : Commit) : Commit :=
  { c with sha := c.sha + offset, patch := some newPatch }

inductive Via where
  | patchId
  | identity
  deriving DecidableEq, Repr

def patchMatch (p : Nat) (d : Commit) : Bool := d.patch == some p
def identMatch (i : Nat) (d : Commit) : Bool := d.ident == some i

/-- The patch-id search; skipped when the recorded commit has no patch id. -/
def byPatch (recorded : Commit) (cs : List Commit) : Option Commit :=
  match recorded.patch with
  | some p => cs.find? (patchMatch p)
  | none => none

/-- The identity search; `nil` when the recorded commit has no identity. -/
def byIdentity (recorded : Commit) (cs : List Commit) : Option Commit :=
  match recorded.ident with
  | some i => cs.find? (identMatch i)
  | none => none

/-- `MergeTrainLand.rewritten_counterpart`: patch-id match first, identity
    (author, author date, message) as the fallback. -/
def rewrittenCounterpart (recorded : Commit) (cs : List Commit) : Option (Commit × Via) :=
  match byPatch recorded cs with
  | some d => some (d, .patchId)
  | none =>
    match byIdentity recorded cs with
    | some d => some (d, .identity)
    | none => none

/-- Before: landed iff the recorded SHA is in the integration. -/
def landedBefore (recorded : Commit) (integration : List Commit) : Bool :=
  integration.any (·.sha == recorded.sha)

/-- After (determinate git, rebased workflow): also landed if the integration
    holds a rewritten counterpart of the recorded commit. -/
def landedAfter (recorded : Commit) (integration : List Commit) : Bool :=
  landedBefore recorded integration || (rewrittenCounterpart recorded integration).isSome

inductive Ancestry where
  | ancestor
  | notAncestor
  | indeterminate
  deriving DecidableEq, Repr

/-- `member_landed?`. `recorded = none` is "no LandedCommit row". `rebased` is the
    `merge_train_rebase_new_base_sha` artifact being present; `recentRow` is
    `trust_recent_build_evidence?`; `baseEquiv` is
    `patch_equivalent_on_landed_base?` (BranchPatchPresence == all_landed). -/
def memberLanded (recorded : Option Commit) (anc : Ancestry) (integration : List Commit)
    (rebased recentRow baseEquiv : Bool) : Bool :=
  match recorded with
  | none => false
  | some r =>
    match anc with
    | .ancestor => true
    | .notAncestor => (rebased && (rewrittenCounterpart r integration).isSome) || baseEquiv
    | .indeterminate => (recentRow && !rebased) || baseEquiv

/-- Before the fix: the build-time row was trusted even after a rebase. -/
def memberLandedBefore (recorded : Option Commit) (anc : Ancestry) (integration : List Commit)
    (rebased recentRow baseEquiv : Bool) : Bool :=
  match recorded with
  | none => false
  | some r =>
    match anc with
    | .ancestor => true
    | .notAncestor => (rebased && (rewrittenCounterpart r integration).isSome) || baseEquiv
    | .indeterminate => recentRow || baseEquiv

/-! ### Rewritten counterparts -/

theorem byPatch_none_iff (r : Commit) (cs : List Commit) :
    byPatch r cs = none ↔ ∀ p, r.patch = some p → ∀ d ∈ cs, d.patch ≠ some p := by
  unfold byPatch
  cases hp : r.patch with
  | none => simp
  | some p => simp [List.find?_eq_none, patchMatch]

theorem byIdentity_none_iff (r : Commit) (cs : List Commit) :
    byIdentity r cs = none ↔ ∀ i, r.ident = some i → ∀ d ∈ cs, d.ident ≠ some i := by
  unfold byIdentity
  cases hi : r.ident with
  | none => simp
  | some i => simp [List.find?_eq_none, identMatch]

/-- The counterpart search answers exactly when some candidate shares the
    recorded patch id or the recorded identity. -/
theorem counterpart_none_iff (r : Commit) (cs : List Commit) :
    rewrittenCounterpart r cs = none ↔
      (∀ p, r.patch = some p → ∀ d ∈ cs, d.patch ≠ some p) ∧
      (∀ i, r.ident = some i → ∀ d ∈ cs, d.ident ≠ some i) := by
  rw [← byPatch_none_iff, ← byIdentity_none_iff]
  unfold rewrittenCounterpart
  cases byPatch r cs <;> cases byIdentity r cs <;> simp

/-- Before: a member that genuinely landed through a rebased train is rejected. -/
theorem before_rejects_rebased :
    let c : Commit := ⟨1, some 7, some 3⟩
    landedBefore c (rebase 100 [c]) = false := by decide

/-- After: any member whose commit was in the train is still recognised once the
    train is cleanly rebased -- provided git can describe the commit at all
    (it has a patch id or an identity). -/
theorem after_accepts_rebased (c : Commit) (cs : List Commit) (offset : Nat)
    (h : c ∈ cs) (hdesc : c.patch.isSome ∨ c.ident.isSome) :
    landedAfter c (rebase offset cs) = true := by
  have hmem : { c with sha := c.sha + offset } ∈ rebase offset cs :=
    List.mem_map.mpr ⟨c, h, rfl⟩
  unfold landedAfter
  apply Bool.or_eq_true_iff.mpr
  right
  cases hcp : rewrittenCounterpart c (rebase offset cs) with
  | some _ => rfl
  | none =>
    obtain ⟨hp, hi⟩ := (counterpart_none_iff _ _).mp hcp
    rcases hdesc with hd | hd
    · cases hc : c.patch with
      | none => rw [hc] at hd; cases hd
      | some p => exact (hp p hc _ hmem hc).elim
    · cases hc : c.ident with
      | none => rw [hc] at hd; cases hd
      | some i => exact (hi i hc _ hmem hc).elim

/-- After: a member whose replayed commit carries a conflict resolution (new
    patch, same identity) is still recognised. -/
theorem after_accepts_conflict_rebased (c : Commit) (cs : List Commit) (offset newPatch i : Nat)
    (h : conflictReplay offset newPatch c ∈ cs) (hi : c.ident = some i) :
    landedAfter c cs = true := by
  unfold landedAfter
  apply Bool.or_eq_true_iff.mpr
  right
  cases hcp : rewrittenCounterpart c cs with
  | some _ => rfl
  | none =>
    obtain ⟨_, hid⟩ := (counterpart_none_iff _ _).mp hcp
    exact absurd (by simp [conflictReplay, hi]) (hid i hi _ h)

/-- Identity is only the fallback: whenever some candidate shares the recorded
    patch id, the answer is a patch-id match carrying that patch. -/
theorem counterpart_prefers_patch (r d : Commit) (cs : List Commit) (p : Nat)
    (hd : d ∈ cs) (hp : r.patch = some p) (hdp : d.patch = some p) :
    ∃ e, rewrittenCounterpart r cs = some (e, .patchId) ∧ e.patch = some p := by
  unfold rewrittenCounterpart
  cases hb : byPatch r cs with
  | some e =>
    refine ⟨e, rfl, ?_⟩
    unfold byPatch at hb
    rw [hp] at hb
    have := List.find?_some hb
    simpa [patchMatch] using this
  | none =>
    exact absurd hdp ((byPatch_none_iff r cs).mp hb p hp d hd)

/-- Soundness of the determinate decision relative to what it compares: no SHA,
    no patch-id and no identity match means not landed. (The identity clause is
    new; see the counterexample below.) -/
theorem after_sound (c : Commit) (integration : List Commit)
    (hsha : ∀ d ∈ integration, d.sha ≠ c.sha)
    (hpatch : ∀ p, c.patch = some p → ∀ d ∈ integration, d.patch ≠ some p)
    (hident : ∀ i, c.ident = some i → ∀ d ∈ integration, d.ident ≠ some i) :
    landedAfter c integration = false := by
  unfold landedAfter landedBefore
  rw [(counterpart_none_iff c integration).mpr ⟨hpatch, hident⟩]
  simp only [Option.isSome_none, Bool.or_false, List.any_eq_false, beq_iff_eq]
  exact hsha

/-- The pre-identity statement (no SHA and no patch match means not landed) no
    longer holds: a candidate with a different patch is accepted on identity. -/
theorem after_sound_counterexample :
    let c : Commit := ⟨1, some 7, some 3⟩
    let other : Commit := ⟨2, some 8, some 3⟩
    other.sha ≠ c.sha ∧ other.patch ≠ c.patch ∧
      rewrittenCounterpart c [other] = some (other, .identity) ∧
      landedAfter c [other] = true := by decide

/-! ### The whole `member_landed?` decision -/

/-- Determinate "not an ancestor": the decision is sound relative to patch-id /
    identity / base patch-equivalence. -/
theorem member_landed_sound_determinate (c : Commit) (integration : List Commit) (rebased recentRow : Bool)
    (hpatch : ∀ p, c.patch = some p → ∀ d ∈ integration, d.patch ≠ some p)
    (hident : ∀ i, c.ident = some i → ∀ d ∈ integration, d.ident ≠ some i) :
    memberLanded (some c) .notAncestor integration rebased recentRow false = false := by
  simp [memberLanded, (counterpart_none_iff c integration).mpr ⟨hpatch, hident⟩]

/-- Indeterminate ancestry: sound only when the build row is not recent. -/
theorem member_landed_sound_indeterminate (c : Commit) (integration : List Commit) (rebased : Bool) :
    memberLanded (some c) .indeterminate integration rebased false false = false := rfl

/-- Indeterminate ancestry after a rebase: the build-time row no longer
    counts, so only base patch-equivalence can verify the member. -/
theorem member_landed_sound_rebased (c : Commit) (integration : List Commit) (recentRow : Bool) :
    memberLanded (some c) .indeterminate integration true recentRow false = false := by
  cases recentRow <;> rfl

/-- No LandedCommit row: never landed. -/
theorem member_landed_requires_row (anc : Ancestry) (integration : List Commit)
    (rebased recentRow baseEquiv : Bool) :
    memberLanded none anc integration rebased recentRow baseEquiv = false := rfl

/-- FINDING (fixed; stated against `memberLandedBefore`). The member's recorded commit `c` was dropped by the conflicted
    replay: the landed integration holds only another member's commit, sharing
    nothing with `c` (SHA, patch, identity), and the branch is not
    patch-equivalent to the base. With determinate ancestry the member is
    correctly reported unverified; with indeterminate ancestry (the pre-rebase
    commit is not in the land Run's object database) the build-time row, written
    earlier in this same workflow, closes it as merged. -/
theorem indeterminate_build_evidence_counterexample :
    let c : Commit := ⟨1, some 7, some 3⟩
    let other : Commit := ⟨102, some 8, some 4⟩
    memberLandedBefore (some c) .notAncestor [other] true true false = false ∧
      memberLandedBefore (some c) .indeterminate [other] true true false = true ∧
      memberLanded (some c) .indeterminate [other] true true false = false := by decide

end RebasedMembers
end SyrusModel
