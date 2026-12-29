/-!
# Access control Phase 3: a landing repair keeps a grader's pass only if nothing it reads changed

After a code-changing landing repair, `Steps::GraderFanout#
partition_evidence_driven_repair_graders` keeps an earlier pass of a grader
instead of rerunning it when the repair could not have reached it. That
retained pass lands in the validation manifest as a `carried_forward` result,
which the landing gate accepts on its fingerprints (`ValidationGate.
reused_not_sha_checked`), so this decision is what binds it to the commit
being landed.

The decision reads two things:

* `repair_affects_target?`: the repair Run's own diff (`step_agent_diff`)
  against the target's source scope, or, for a repo-wide target, against its
  dependencies' scopes;
* `reusable_repair_fingerprints?`: command and environment fingerprints, and
  the input fingerprint (the hash of every file in the target's and its
  dependencies' scopes) only when the target *itself* has a scope.

The repair's diff is not everything that changed in its iteration: `format`
and `generate` run after it and commit their own changes. For a repo-wide
target with a scoped dependency, such a change was invisible to both checks,
and the earlier pass was kept (`kept_after_generated_change`).

A repo-wide target with *no* scoped dependency is kept after any narrow
repair by design (`.syrus.yml` docs, `metadata.always_rerun`): its input
fingerprint is the whole repository, so comparing it would rerun it after
every repair. The model states that as the boundary of the property.

The full per-grader decision (`decision`) wraps that fingerprint rule:

* a repair with an empty diff carries nothing forward; a grader with no
  earlier pass, or with `metadata.always_rerun`, always reruns
  (`always_rerun_never_carried`);
* a grader the repair affects reruns -- unless it is a CI-mode grader with a
  focused counterpart (same grader type and project, `focused` mode) and the
  repair touched no suite-wide input (`focused_substitute_for`). Then its
  earlier pass is carried forward *without* a fingerprint comparison and the
  focused grader is scheduled to re-check the repair (`.substitute`). This is
  deliberate: re-running a whole passed CI suite after each landing fix cost
  about an hour per round; a regression the focused run misses surfaces in the
  main grader after landing. So a carried pass no longer means nothing the
  grader reads changed (`substitute_carries_affected`); it means that, or that
  a focused re-check was scheduled (`carried_unchanged_or_rechecked`).
* otherwise the earlier pass is kept iff `keepAfter` holds (`.keep`), and a
  kept pass still means nothing the target reads changed whenever it reads a
  scoped set of files (`kept_nothing_read_changed`).

Files are numbers; a scope is a list of files.
-/

namespace SyrusModel
namespace RepairReuse

def hits (scope files : List Nat) : Bool := files.any (scope.contains ·)

structure Case where
  /-- The target's own source scope (empty: repo-wide). -/
  own : List Nat
  /-- The union of its dependencies' source scopes. -/
  deps : List Nat
  /-- Files in the repair Run's own diff. -/
  agent : List Nat
  /-- Files changed by later steps of the iteration (format, generate). -/
  post : List Nat
  deriving DecidableEq, Repr

/-- The scope the input fingerprint hashes, when there is one. -/
def Case.scope (c : Case) : List Nat := c.own ++ c.deps

/-- Whether the input fingerprint changed: some changed file is in its scope.
    (Idealised: a hash differs exactly when a hashed file changed.) -/
def inputChanged (c : Case) : Bool := hits c.scope (c.agent ++ c.post)

/-- `repair_affects_target?` on the repair's own diff. -/
def repairAffects (c : Case) : Bool :=
  if c.own.isEmpty then hits c.deps c.agent else hits c.scope c.agent

/-- Before: input fingerprint compared only for a target with its own scope. -/
def keepBefore (c : Case) : Bool :=
  !repairAffects c && (c.own.isEmpty || !inputChanged c)

/-- After: compared whenever the closure has any scope (`scoped_closure?`). -/
def keepAfter (c : Case) : Bool :=
  !repairAffects c && (c.scope.isEmpty || !inputChanged c)

/-- The counterexample: a repo-wide target depending on scope `[1]`; the repair
    changed file 2, `generate` then changed file 1. The pass was kept. -/
theorem kept_after_generated_change :
    keepBefore ⟨[], [1], [2], [1]⟩ = true ∧ inputChanged ⟨[], [1], [2], [1]⟩ = true := by decide

theorem hits_false {scope files : List Nat} (h : hits scope files = false) :
    ∀ f ∈ files, f ∉ scope := by
  intro f hf hs
  have : hits scope files = true := List.any_eq_true.mpr ⟨f, hf, by simpa using hs⟩
  rw [h] at this; exact Bool.noConfusion this

/-- After the fix, a kept pass means no file the target reads changed in the
    whole iteration, whoever changed it -- whenever the target reads a scoped
    set of files at all. -/
theorem keepAfter_nothing_read_changed (c : Case) (h : keepAfter c = true) (hs : c.scope ≠ []) :
    ∀ f ∈ c.agent ++ c.post, f ∉ c.scope := by
  simp only [keepAfter, Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true'] at h
  obtain ⟨_, h2⟩ := h
  rcases h2 with he | hi
  · exact absurd (List.isEmpty_iff.mp he) hs
  · exact hits_false hi

/-- The fix only ever reruns more: it never keeps a pass the old rule reran. -/
theorem keepAfter_implies_keepBefore (c : Case) (h : keepAfter c = true) : keepBefore c = true := by
  simp only [keepAfter, keepBefore, Case.scope, Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true'] at h ⊢
  obtain ⟨h1, h2⟩ := h
  refine ⟨h1, ?_⟩
  rcases h2 with he | hi
  · left; simp [List.isEmpty_iff] at he ⊢; exact he.1
  · right; exact hi

/-- And it changes the decision only for a repo-wide target whose dependencies
    have a scope -- the gap. Scoped targets and fully repo-wide targets are
    decided as before. -/
theorem keep_differs_only_for_scoped_dependencies (c : Case) (h : keepAfter c ≠ keepBefore c) :
    c.own = [] ∧ c.deps ≠ [] := by
  cases ho : c.own with
  | cons a l =>
    exfalso; apply h
    simp [keepAfter, keepBefore, Case.scope, ho]
  | nil =>
    refine ⟨rfl, fun hd => h ?_⟩
    simp [keepAfter, keepBefore, Case.scope, ho, hd]

/-! ## The full decision of `partition_evidence_driven_repair_graders` -/

structure Grader where
  /-- The grader passed in an earlier iteration of this loop. -/
  priorPass : Bool
  /-- `metadata.always_rerun == true`. -/
  alwaysRerun : Bool
  /-- `grader_mode == "ci"`. -/
  ciMode : Bool
  /-- The plan has a `focused` grader of the same type and project. -/
  hasFocused : Bool
  /-- The repair's diff touches a `SUITE_WIDE_REPAIR_INPUTS` file. -/
  suiteWide : Bool
  deriving DecidableEq, Repr

inductive Decision where
  /-- The grader runs again. -/
  | rerun
  /-- The earlier pass is carried forward on matching fingerprints. -/
  | keep
  /-- The earlier pass is carried forward; a focused grader re-checks the repair. -/
  | substitute
  deriving DecidableEq, Repr

/-- `focused_substitute_for(grader, repair_files)` is non-nil. -/
def Grader.focused (g : Grader) : Bool := g.ciMode && g.hasFocused && !g.suiteWide

def decision (g : Grader) (c : Case) : Decision :=
  if c.agent.isEmpty then .rerun
  else if !g.priorPass then .rerun
  else if g.alwaysRerun then .rerun
  else if repairAffects c then (if g.focused then .substitute else .rerun)
  else if keepAfter c then .keep
  else .rerun

/-- Carried forward, by either path. -/
def carried (g : Grader) (c : Case) : Bool := decision g c != .rerun

theorem always_rerun_never_carried (g : Grader) (c : Case) (h : g.alwaysRerun = true) :
    carried g c = false := by
  simp [carried, decision, h]

/-- A pass kept on its fingerprints is exactly the fingerprint rule. -/
theorem decision_keep_iff (g : Grader) (c : Case) :
    decision g c = .keep ↔
      (c.agent ≠ [] ∧ g.priorPass = true ∧ g.alwaysRerun = false ∧ keepAfter c = true) := by
  unfold decision
  cases ha : c.agent.isEmpty <;> cases hp : g.priorPass <;> cases hr : g.alwaysRerun <;>
    cases hra : repairAffects c <;> cases hk : keepAfter c <;> cases hf : g.focused <;>
    simp_all [List.isEmpty_iff, keepAfter]

/-- A pass kept on its fingerprints means nothing the target reads changed. -/
theorem kept_nothing_read_changed (g : Grader) (c : Case) (h : decision g c = .keep)
    (hs : c.scope ≠ []) : ∀ f ∈ c.agent ++ c.post, f ∉ c.scope :=
  keepAfter_nothing_read_changed c ((decision_keep_iff g c).mp h).2.2.2 hs

/-- A carried pass: either nothing it reads changed (when it reads a scope), or a
    focused re-check was scheduled because the repair touched it. -/
theorem carried_unchanged_or_rechecked (g : Grader) (c : Case) (h : carried g c = true)
    (hs : c.scope ≠ []) :
    (decision g c = .keep ∧ ∀ f ∈ c.agent ++ c.post, f ∉ c.scope) ∨
      (decision g c = .substitute ∧ repairAffects c = true ∧ g.ciMode = true ∧
        g.hasFocused = true ∧ g.suiteWide = false) := by
  cases hd : decision g c with
  | rerun => simp [carried, hd] at h
  | keep => exact Or.inl ⟨rfl, kept_nothing_read_changed g c hd hs⟩
  | substitute =>
    right
    refine ⟨rfl, ?_⟩
    unfold decision at hd
    cases ha : c.agent.isEmpty <;> cases hp : g.priorPass <;> cases hr : g.alwaysRerun <;>
      cases hra : repairAffects c <;> cases hk : keepAfter c <;> cases hf : g.focused <;>
      simp_all [Grader.focused]

/-- The previous guarantee "a carried pass means nothing it reads changed" no
    longer holds, by design: a passed CI suite whose scope the repair touched is
    carried forward and re-checked by its focused counterpart. -/
theorem substitute_carries_affected :
    let g : Grader := ⟨true, false, true, true, false⟩
    let c : Case := ⟨[1], [], [1], []⟩
    carried g c = true ∧ decision g c = .substitute ∧ inputChanged c = true := by
  decide

/-- The fingerprint rule alone never carries a pass the old rule reran; the
    focused-substitute path does (by design). -/
theorem substitute_carries_what_old_rule_reran :
    let g : Grader := ⟨true, false, true, true, false⟩
    let c : Case := ⟨[1], [], [1], []⟩
    carried g c = true ∧ keepBefore c = false := by
  decide

inductive Shard where
  | passed | testFailed | infrastructureFailed | inconclusive | cancelled
  deriving DecidableEq

def selected : Shard → Bool
  | .testFailed | .infrastructureFailed | .inconclusive => true
  | _ => false

/-- A terminal immutable grader, classified by GraderOutcome. A failed step
    marked stopped is cancelled. Non-failed terminal steps (including skips)
    never enter selection and share the retained branch. sameSnapshot combines
    placement, snapshot id and equality of all recorded identity fields.
    We condition on the stopping iteration, distributed execution, an eligible
    unsuperseded collector, published ref, matching mutation HEAD, a first Run
    for authentication, placement and job gates, verified publication and
    unchanged locked batch identity. Each failed guard aborts before reset,
    so none can add a retained member to an executed batch. -/
structure Member where
  outcome : Shard
  sameSnapshot : Bool

def accepts (batch : List Member) : Bool :=
  batch.all (·.sameSnapshot) && batch.any (fun m => selected m.outcome)

/-- The specification depends on the typed failure, independently of the filter. -/
def red (s : Shard) : Prop :=
  s = .testFailed ∨ s = .infrastructureFailed ∨ s = .inconclusive

/-- None is a queued shard with the previous attempt's result cleared.
    The Run history stays available for audit. -/
def reset (m : Member) : Option Shard :=
  if selected m.outcome then none else some m.outcome

theorem rerun_partition (batch : List Member) :
    (batch.filter fun m => selected m.outcome).length +
    (batch.filter fun m => !(selected m.outcome)).length = batch.length := by
  induction batch with
  | nil => rfl
  | cons m ms ih =>
    cases h : selected m.outcome <;> simp [List.filter, h] <;> omega

theorem rerun_graders_never_carries_red_forward (m : Member) :
    reset m = none ↔ red m.outcome := by
  rcases m with ⟨s, same⟩
  cases s <;> simp [reset, selected, red]

theorem rerun_kept_nothing_read_changed {batch : List Member} (ok : accepts batch)
    {m : Member} (member : m ∈ batch) {old : Shard} (kept : reset m = some old) :
    m.sameSnapshot ∧ old = m.outcome ∧ ¬ red old := by
  simp only [accepts, Bool.and_eq_true] at ok
  have same := List.all_eq_true.mp ok.1 m member
  refine ⟨same, ?_⟩
  rcases m with ⟨s, same⟩
  cases s <;> simp [reset, selected] at kept <;> subst old <;> simp [red]

end RepairReuse
end SyrusModel
