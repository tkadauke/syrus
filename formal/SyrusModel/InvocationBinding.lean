/-!
# DOC-44 Phase 4: "approve once" authorizes the invocation the owner saw

DOC-44: "Authorization is committed when the external effect becomes possible,
not merely when requested"; "Leases cannot cross actors, resources, or
instances".

Approving a request once (`Permissions::AuthorizationDecision#issue_invocation!`)
issues two authorities for the same call: an `AuthorizedInvocation` that names
the tool and is replayed by `PendingActions::AuthorizedToolCall`
(InvocationClaim.lean), and a one-use `PermissionLease` of duration
`invocation` (`AuthorityGrant::Invocation#persist!`). The replay's
revalidation consumes that lease, so the call runs once. Until then the lease
is ordinary authority: `Permissions::LeaseAuthorizer` admits any call whose
capability matches, whose operation equals the lease's (any, for a
family-wide lease), whose effects the lease grants, and whose
`InvocationFingerprint` equals the lease's. The fingerprint is a digest of the
operation's normalized arguments only (`descriptor.normalize_fingerprint`): it
names neither the tool nor the operation.

So the binding from an approval to the effect it permits rests on two
premises about the registry, stated here as `Sensitive` and `Separated`:

* every argument that changes a tool's effect changes its fingerprint;
* within one operation, equal fingerprints mean the same tool.

`approval_binds` proves that under both premises a call admitted by an
operation-scoped approve-once lease has exactly the effect of the call the
owner approved. Both premises hold over the whole `McpToolRegistry`, as checked
by `spec/formal/invocation_binding_registry_spec.rb`; in particular, every tool
on a surface now has its own operation. `before_shared_operation` retains the
abstract counterexample showing why that separation is necessary. A
family-wide lease drops the operation from the binding altogether
(`family_wide_crosses_operations`): it is an operator's explicit choice of
breadth.

Reserved chat and Job leases are outside this approve-once model. The
reservation path cannot accept an invocation-duration lease. LeaseScope
models its coverage check separately.

The decision itself (`admits`) is checked against the Ruby by the
`invocation_binding` fixture.
-/

namespace SyrusModel
namespace InvocationBinding

/-! ## The lease decision, over the facts `LeaseAuthorizer` reads -/

/-- A call measured against an approve-once lease issued for another call of
the same capability. -/
structure Call where
  /-- The lease was issued family-wide (`operation: nil`). -/
  familyWide : Bool
  /-- The call classifies to the lease's operation. -/
  sameOperation : Bool
  /-- The call is to the tool the owner approved. -/
  sameTool : Bool
  /-- `InvocationFingerprint` of the call equals the lease's. -/
  fingerprintEqual : Bool
  /-- Every effect of the call is among the lease's. -/
  effectsGranted : Bool
  deriving DecidableEq, Repr

/-- `LeaseAuthorizer#call` over an unrevoked, unexpired, unused invocation
lease: `PermissionLease.for_invocation` (operation equal, or nil) then
`PermissionLease#available?` (effects, then `Duration::Invocation`: the
fingerprint). The tool is not an input. -/
def admits (c : Call) : Bool :=
  (c.familyWide || c.sameOperation) && c.effectsGranted && c.fingerprintEqual

/-- Every call. -/
def calls : List Call := Id.run do
  let mut out := []
  for f in [false, true] do
    for o in [false, true] do
      for t in [false, true] do
        for p in [false, true] do
          for e in [false, true] do
            out := out ++ [⟨f, o, t, p, e⟩]
  return out

#guard calls.length == 32

/-- An operation-scoped lease admits only its own operation, its granted
effects and its fingerprint. -/
theorem operation_scoped (c : Call) (hf : c.familyWide = false) (h : admits c = true) :
    c.sameOperation = true ∧ c.effectsGranted = true ∧ c.fingerprintEqual = true := by
  cases c; simp_all [admits]

/-- The counterexample: a different tool of the same operation, with the same
effects and fingerprint, is admitted. -/
theorem before_shared_operation :
    admits ⟨false, true, false, true, true⟩ = true := by decide

/-- A family-wide lease admits another operation of the capability. -/
theorem family_wide_crosses_operations :
    admits ⟨true, false, false, true, true⟩ = true := by decide

/-- The tool never changes the decision. -/
theorem tool_irrelevant (c : Call) : admits { c with sameTool := !c.sameTool } = admits c := by
  cases c; rfl

/-! ## Soundness of the binding, over an abstract registry -/

/-- A registry: each tool's operation, each operation's fingerprint
normalizer, and what a call does. -/
structure Registry (Tool Args Norm Effect : Type) where
  op : Tool → Nat
  norm : Nat → Args → Norm
  effect : Tool → Args → Effect

variable {Tool Args Norm Effect : Type}

/-- An operation-scoped approve-once lease, issued for the call the owner saw. -/
structure Lease (Norm : Type) where
  op : Nat
  fp : Norm

def issue (r : Registry Tool Args Norm Effect) (t : Tool) (a : Args) : Lease Norm :=
  ⟨r.op t, r.norm (r.op t) a⟩

def admitsCall (r : Registry Tool Args Norm Effect) (l : Lease Norm) (t : Tool) (a : Args) : Prop :=
  r.op t = l.op ∧ r.norm (r.op t) a = l.fp

/-- Every argument that changes a tool's effect changes its fingerprint
(checked over the registry by the conformance spec). -/
def Sensitive (r : Registry Tool Args Norm Effect) : Prop :=
  ∀ t a a', r.norm (r.op t) a = r.norm (r.op t) a' → r.effect t a = r.effect t a'

/-- Within one operation, equal fingerprints mean the same tool. -/
def Separated (r : Registry Tool Args Norm Effect) : Prop :=
  ∀ t t' a a', r.op t = r.op t' → r.norm (r.op t) a = r.norm (r.op t') a' → t = t'

/-- An admitted call has the approved call's effect. -/
theorem approval_binds (r : Registry Tool Args Norm Effect) (hs : Sensitive r) (hp : Separated r)
    (t₀ t : Tool) (a₀ a : Args) (h : admitsCall r (issue r t₀ a₀) t a) :
    r.effect t a = r.effect t₀ a₀ := by
  obtain ⟨ho, hn⟩ := h
  simp only [issue] at ho hn
  have ht : t = t₀ := hp t t₀ a a₀ ho hn
  subst ht
  exact hs t a a₀ hn

/-- Without `Separated`, `Sensitive` alone is not enough: two tools of one
operation, the same arguments, different effects. -/
def sharedOperation : Registry Bool Unit Unit Bool where
  op := fun _ => 0
  norm := fun _ _ => ()
  effect := fun t _ => t

theorem shared_operation_sensitive : Sensitive sharedOperation := by
  intro t a a' _; rfl

theorem before_shared_operation_crosses :
    admitsCall sharedOperation (issue sharedOperation false ()) true () ∧
      sharedOperation.effect true () ≠ sharedOperation.effect false () := by
  refine ⟨⟨rfl, rfl⟩, by decide⟩

end InvocationBinding
end SyrusModel
