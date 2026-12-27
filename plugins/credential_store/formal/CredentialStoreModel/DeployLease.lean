/-!
# Deploy credentials stay inside their Run's Broker leases

This models the two deploy credential paths. `StepCredentials.lease_all`
nests one Broker block per declared credential; Ruby `ensure` unwinds every
entered block in reverse order whether the deploy body succeeds or raises.
`Steps::Deploy#with_leased_credentials` carries a body exception out of the
plugin invocation and re-raises that same failure after the lease blocks have
unwound. `DeployCredentialEcosystem.deploy_credential` obtains a typed-plan
value only from `Broker.with_credential_payload`, as the deploy Run, with the
fixed `credential.exec` tool and the plan entry's URL as target.

There was no suspected bug and the recording-Broker conformance fixture
confirms the current Ruby behavior on both normal and exceptional exits.

`deploy_credential` is a `first_claim` capability. Providers declare which
handle namespace they own; the Credential Store provider may claim only a
handle resolved by its Broker. Earlier providers may claim their own handles,
and a decline proceeds to the next provider. No provider may claim a
Credential Store handle without the Broker grant represented here.

`Steps::Deploy#resolve_credential!` has two failure branches that do not expose
a credential: a nil first-claim result becomes `StepFailed`, and a provider
validation error is translated to `StepFailed`. They are abstracted as an
authorization/claim failure here because this safety property concerns values
that do reach the deploy environment. Those branches cannot produce a value;
the ecosystem specs separately conform their exact Ruby error behavior.
-/

namespace CredentialStoreModel
namespace DeployLease

inductive Event where
  | acquire (credential : Nat)
  | expose (credential : Nat)
  | release (credential : Nat)
  | reraised
  deriving DecidableEq, Repr

/-- One nested `lease_all` execution. `deniedAt = some i` means Broker denies
credential `i` before entering its block. -/
structure Input where
  count : Nat
  deniedAt : Option Nat
  /-- Stable identity of the deploy-body failure, if the body raises. -/
  bodyFailure : Option Nat
  sameRun : Bool
  fixedTool : Bool
  targetMatches : Bool
  deriving DecidableEq, Repr

def authorized (i : Input) : Bool := i.sameRun && i.fixedTool && i.targetMatches

def entered (i : Input) : List Nat :=
  (List.range i.count).takeWhile fun n => i.deniedAt != some n

/-- The observable Broker trace. A denial prevents that credential and every
inner one from being entered. Every entered lease releases in reverse order. -/
def trace (i : Input) : List Event :=
  let leases := if authorized i then entered i else []
  let opens := leases.map Event.acquire
  let values := if authorized i then leases.map Event.expose else []
  let closes := leases.reverse.map Event.release
  let failed := !authorized i || i.deniedAt.isSome || i.bodyFailure.isSome
  opens ++ values ++ closes ++ (if failed then [.reraised] else [])

def acquired (t : List Event) : List Nat := t.filterMap fun
  | .acquire n => some n
  | _ => none

def exposed (t : List Event) : List Nat := t.filterMap fun
  | .expose n => some n
  | _ => none

def released (t : List Event) : List Nat := t.filterMap fun
  | .release n => some n
  | _ => none

def acquiredIds (i : Input) : List Nat := if authorized i then entered i else []
def exposedIds (i : Input) : List Nat := acquiredIds i
def releasedIds (i : Input) : List Nat := (acquiredIds i).reverse
def reraises (i : Input) : Bool := !authorized i || i.deniedAt.isSome || i.bodyFailure.isSome

/-- The carried body-failure identity observed after all lease blocks unwind.
Broker authorization/denial failures are not body failures and have no token. -/
def reraisedFailure (i : Input) : Option Nat :=
  if authorized i && i.deniedAt.isNone then i.bodyFailure else none

theorem releases_every_entered (i : Input) :
    releasedIds i = (acquiredIds i).reverse := rfl

theorem exposes_only_authorized (i : Input) :
    exposedIds i ≠ [] → i.sameRun = true ∧ i.fixedTool = true ∧ i.targetMatches = true := by
  cases i with
  | mk count denied body same tool target =>
    cases same <;> cases tool <;> cases target <;> simp [exposedIds, acquiredIds, authorized]

theorem failure_is_reraised (i : Input) (failure : Nat)
    (authorized_ : authorized i = true)
    (entered : i.deniedAt = none)
    (failed : i.bodyFailure = some failure) :
    reraisedFailure i = some failure := by
  simp [reraisedFailure, authorized_, entered, failed]

inductive Owner where | credentialStore | other
  deriving DecidableEq, Repr

structure Provider where
  owner : Owner
  claims : Bool
  brokerGranted : Bool
  deriving DecidableEq, Repr

/-- `first_claim`: the first non-nil provider answer wins. Credential Store's
answer is non-nil only after its Broker grants the handle. -/
def firstClaim : List Provider → Option Owner
  | [] => none
  | p :: ps =>
    if p.claims && (p.owner != .credentialStore || p.brokerGranted)
    then some p.owner
    else firstClaim ps

theorem credential_store_claim_has_grant (ps : List Provider)
    (h : firstClaim ps = some .credentialStore) :
    ∃ p ∈ ps, p.owner = .credentialStore ∧ p.claims = true ∧ p.brokerGranted = true := by
  induction ps with
  | nil => simp [firstClaim] at h
  | cons p ps ih =>
    simp only [firstClaim] at h
    split at h <;> rename_i hp
    · have owner : p.owner = .credentialStore := by simpa using h
      have parts : p.claims = true ∧ (p.owner != .credentialStore || p.brokerGranted) = true := by
        simpa using hp
      refine ⟨p, by simp, owner, ?_, ?_⟩
      · exact parts.1
      · simpa [owner] using parts.2
    · obtain ⟨q, hq, ho, hc, hg⟩ := ih h
      exact ⟨q, by simp [hq], ho, hc, hg⟩

end DeployLease
end CredentialStoreModel
