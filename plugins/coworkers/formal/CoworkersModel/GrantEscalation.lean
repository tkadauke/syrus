/-!
# Grant escalation requires confirmation and respects the catalog maximum

This models `GrantUpdate#call`, its policy, scope and constraint escalation
detectors, and the pending-action confirmation path.  A grant is the product
of a policy rank and two abstract authority dimensions.  The latter stand for
scope identity and constraint permissiveness; their concrete shapes are not
modelled, only the three Ruby predicates' boolean answers.

`all_schedules_safe` covers every finite sequence of proposed changes.  The
domain permits arbitrary natural-number policy ranks and a fixed catalog
maximum, starts from a policy at or below that maximum, and treats each update
as atomic (matching the permission-rule transaction).  Catalog mutation,
invalid scopes/constraints, and the internal shapes used to compute the two
abstract detector results are outside the domain; Ruby conformance exercises
true and false results for every detector and the real confirmation replay.
-/

namespace CoworkersModel
namespace GrantEscalation

structure Grant where
  policy : Nat
  scope : Bool
  permissiveConstraints : Bool
  deriving DecidableEq, Repr

structure Request where
  target : Grant
  confirmed : Bool
  deriving DecidableEq, Repr

structure Applied where
  before : Grant
  after : Grant
  confirmed : Bool
  deriving DecidableEq, Repr

structure State where
  maximum : Nat
  grant : Grant
  applied : List Applied := []
  deriving DecidableEq, Repr

def policyEscalated (before after : Grant) : Bool := before.policy < after.policy

def scopeEscalated (before after : Grant) : Bool :=
  before.policy != 0 && before.scope != after.scope

def constraintsEscalated (before after : Grant) : Bool :=
  before.policy != 0 && after.policy != 0 &&
    !before.permissiveConstraints && after.permissiveConstraints

def grows (before after : Grant) : Bool :=
  policyEscalated before after || scopeEscalated before after || constraintsEscalated before after

/-- `GrantUpdate#call`: the catalog maximum is checked before confirmation,
and any one of the three escalation predicates requires confirmation. -/
def update (s : State) (request : Request) : State :=
  if request.target.policy > s.maximum then s
  else if grows s.grant request.target && !request.confirmed then s
  else { s with grant := request.target,
                applied := ⟨s.grant, request.target, request.confirmed⟩ :: s.applied }

def run (s : State) (requests : List Request) : State := requests.foldl update s

def Safe (s : State) : Prop :=
  s.grant.policy ≤ s.maximum ∧
    ∀ event ∈ s.applied,
      event.after.policy ≤ s.maximum ∧ (grows event.before event.after → event.confirmed = true)

theorem update_safe (s : State) (request : Request) (h : Safe s) : Safe (update s request) := by
  rcases h with ⟨hmax, hevents⟩
  simp only [update]
  split <;> rename_i hcatalog
  · exact ⟨hmax, hevents⟩
  · split <;> rename_i hconfirmation
    · exact ⟨hmax, hevents⟩
    · constructor
      · change request.target.policy ≤ s.maximum
        omega
      · intro event hevent
        simp only [List.mem_cons] at hevent
        rcases hevent with rfl | hevent
        · constructor
          · change request.target.policy ≤ s.maximum
            omega
          · intro hgrows
            cases hc : request.confirmed <;> simp_all
        · exact hevents event hevent

theorem update_preserves_maximum (s : State) (request : Request) :
    (update s request).maximum = s.maximum := by
  unfold update
  split
  · rfl
  · split <;> rfl

theorem run_preserves_maximum (s : State) (requests : List Request) :
    (run s requests).maximum = s.maximum := by
  induction requests generalizing s with
  | nil => rfl
  | cons request rest ih =>
      simp only [run, List.foldl_cons]
      change (run (update s request) rest).maximum = s.maximum
      rw [ih, update_preserves_maximum]

theorem run_safe (s : State) (requests : List Request) (h : Safe s) : Safe (run s requests) := by
  induction requests generalizing s with
  | nil => simpa [run] using h
  | cons request rest ih =>
      simp only [run, List.foldl_cons]
      exact ih (update s request) (update_safe s request h)

def initial (maximum : Nat) (grant : Grant) : State := { maximum, grant }

theorem all_schedules_safe (maximum : Nat) (grant : Grant) (h : grant.policy ≤ maximum)
    (requests : List Request) : Safe (run (initial maximum grant) requests) := by
  apply run_safe
  simp [Safe, initial, h]

theorem every_growth_was_confirmed (maximum : Nat) (grant : Grant)
    (h : grant.policy ≤ maximum) (requests : List Request) :
    ∀ event ∈ (run (initial maximum grant) requests).applied,
      grows event.before event.after → event.confirmed = true := by
  exact fun event member => (all_schedules_safe maximum grant h requests).2 event member |>.2

theorem catalog_maximum_never_exceeded (maximum : Nat) (grant : Grant)
    (h : grant.policy ≤ maximum) (requests : List Request) :
    (run (initial maximum grant) requests).grant.policy ≤ maximum := by
  have hs := (all_schedules_safe maximum grant h requests).1
  rwa [run_preserves_maximum, initial] at hs

end GrantEscalation
end CoworkersModel
