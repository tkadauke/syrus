/-!
# A failed token rotation or refresh never loses a working link (F233)

**Rotation.** `ConnectedAccounts::TokenBroker.connect!` replaces an
instance account's token: it creates the new credential, points the account
at it, marks the previous credential revoked and audits the rotation in one
transaction, and asks the provider to revoke the previous token. The
provider revoke ran first, inside the transaction, so a later write that
failed rolled the account back to a token the provider had already revoked
(`before_rotation_loses_link`). It now runs after the commit.

**Refresh.** `CredentialStore::Broker.refresh_credential!` replaces an
OAuth payload under the credential's row lock, computing the replacement
from the payload it re-read there; a raising refresh rolls back. So
concurrent refreshes each refresh from the latest tokens, and a failed one
leaves the stored tokens as they were.

Proved over every step a rotation can fail at: the account always holds a
token the provider still honours (`rotation_keeps_a_working_token`), and a
completed rotation holds the new one (`rotation_completes`). Over every
interleaving of two refreshes, each failing or not: the stored tokens are
always ones the provider issued last (`refresh_never_stale`).
-/

namespace ConnectedAccountsModel
namespace TokenRotation

/-- Where a rotation fails, if at all: before any write, in the database
writes (rolled back), or in the provider revoke (after commit, now). -/
inductive Fail where | none | dbWrite | providerRevoke deriving DecidableEq, Repr

structure S where
  /-- The token the account points at: 0 the old one, 1 the new one. -/
  held : Nat
  oldRevokedAtProvider : Bool
  deriving DecidableEq, Repr

def init : S := ⟨0, false⟩

/-- `revokeFirst`: the old order (provider revoke, then the writes). -/
def rotate (revokeFirst : Bool) (f : Fail) : S :=
  if revokeFirst then
    -- the provider revoke happens before the writes, whatever follows
    match f with
    | .none => ⟨1, true⟩
    | .dbWrite => ⟨0, true⟩
    | .providerRevoke => ⟨1, false⟩
  else
    match f with
    | .none => ⟨1, true⟩
    | .dbWrite => ⟨0, false⟩
    | .providerRevoke => ⟨1, false⟩

def working (s : S) : Bool := s.held == 1 || !s.oldRevokedAtProvider

def fails : List Fail := [.none, .dbWrite, .providerRevoke]

theorem rotation_keeps_a_working_token : fails.all (fun f => working (rotate false f)) = true := by decide

theorem rotation_completes : (rotate false .none).held = 1 := by decide

theorem before_rotation_loses_link : working (rotate true .dbWrite) = false := by decide

/-- Provider validation precedes serialization. The add operation observes
the current live credential under the lock, even when the account was absent
at the start of validation. A revoked or absent account has no live token. -/
def addOnly (live : Option Nat) (token : Nat) : Option Nat :=
  match live with
  | some old => some old
  | none => some token

theorem concurrent_add_keeps_first (first second : Nat) :
    addOnly (addOnly none first) second = some first := by rfl

/-! ## Refresh -/

/-- The provider's current generation of tokens, and the stored one. A
refresh under the lock reads the stored generation and, on success, stores
the next one the provider issues. -/
structure R where
  issued : Nat
  stored : Nat
  deriving DecidableEq, Repr

def refresh (ok : Bool) (r : R) : R :=
  if ok && r.stored == r.issued then ⟨r.issued + 1, r.issued + 1⟩ else r

def run (r : R) : List Bool → R
  | [] => r
  | o :: os => run (refresh o r) os

def outcomes : List (List Bool) :=
  [true, false].flatMap fun a => [true, false].map fun b => [a, b]

/-- Refreshes are serialized by the lock, so two of them are one after the
other in either order; the stored tokens are always the latest issued. -/
theorem refresh_never_stale :
    outcomes.all (fun os => (run ⟨0, 0⟩ os).stored == (run ⟨0, 0⟩ os).issued) = true := by decide

end TokenRotation
end ConnectedAccountsModel
