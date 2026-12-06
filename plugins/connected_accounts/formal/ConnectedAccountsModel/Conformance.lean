import ConnectedAccountsModel.TokenRotation
import SyrusModel.Oracle.Protocol

/-!
# The connected_accounts decisions as oracle models (formal/ORACLE.md)

Served by `connected_accounts_oracle` (`ConnectedAccountsModel.Oracle`);
`formal/regenerate-fixtures` writes
`plugins/connected_accounts/formal/fixtures/<name>.json`, which the specs
under `plugins/connected_accounts/spec/formal/` compare with the Ruby.

* `token_rotation`: both halves of `TokenRotation`. A `rotate` case is
  `rotate false f` (the current order) for each place `f` a rotation can
  fail; a `refresh` case is `run ⟨0, 0⟩ os` for each pair of refresh
  outcomes `os`. These are the inputs `rotation_keeps_a_working_token`,
  `rotation_completes` and `refresh_never_stale` quantify over.
-/

namespace ConnectedAccountsModel
namespace Conformance

open Lean SyrusModel.Oracle TokenRotation

/-! ## `token_rotation`: `TokenBroker.connect!` and `TokenMaintenance.call` -/

def failTable : List (Fail × String) :=
  [(.none, "none"), (.dbWrite, "db_write"), (.providerRevoke, "provider_revoke")]

structure TokenRotationInput where
  /-- `"rotate"` (`TokenBroker.connect!` over an existing instance account)
  or `"refresh"` (two `TokenMaintenance.call`s on one expiring account). -/
  operation : String
  /-- `rotate`: where the rotation fails, if at all. -/
  fail : Option String := none
  /-- `refresh`: whether each of the two provider refreshes succeeds. -/
  refreshes : Option (List Bool) := none
  deriving ToJson, FromJson

structure TokenRotationOutput where
  /-- `rotate`: the token the account points at, 0 the old one, 1 the new one. -/
  held : Option Nat := none
  /-- `rotate`: the provider revoked the old token. -/
  old_revoked_at_provider : Option Bool := none
  /-- `rotate`: the account holds a token the provider still honours. -/
  working : Option Bool := none
  /-- `refresh`: the generation of tokens the provider issued last. -/
  issued : Option Nat := none
  /-- `refresh`: the generation of tokens stored on the credential. -/
  stored : Option Nat := none
  deriving ToJson, FromJson

def tokenRotationAnswer (i : TokenRotationInput) : Except String TokenRotationOutput :=
  match i.operation, i.fail, i.refreshes with
  | "rotate", some f, none => do
    let f ← enumFromJson "failure" failTable (toJson f)
    let s := rotate false f
    pure { held := some s.held, old_revoked_at_provider := some s.oldRevokedAtProvider, working := some (working s) }
  | "refresh", none, some os =>
    if os.length == 2 then
      let r := run ⟨0, 0⟩ os
      pure { issued := some r.issued, stored := some r.stored }
    else throw "refreshes must have two entries"
  | op, _, _ => throw s!"bad input for operation {op.quote}"

def inputs : List TokenRotationInput :=
  (fails.map fun f => { operation := "rotate", fail := (failTable.find? (·.1 == f)).map (·.2) }) ++
  (outcomes.map fun os => { operation := "refresh", refreshes := some os })

def tokenRotation : Model :=
  Model.ofPartial "token_rotation" .fixture tokenRotationAnswer inputs

/-- The connected_accounts models, in fixture order. -/
def models : List Model := [tokenRotation]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard tokenRotation.fixtureInputs.length == 7
-- `rotation_keeps_a_working_token` and `refresh_never_stale`.
#guard inputs.all fun i => match tokenRotationAnswer i with
  | .ok o => o.working != some false && o.issued == o.stored
  | .error _ => false
-- `rotation_completes`.
#guard (tokenRotationAnswer { operation := "rotate", fail := some "none" }).toOption.map (·.held) == some (some 1)
#guard (tokenRotationAnswer { operation := "rotate", fail := some "later" }).toOption.isNone
#guard (tokenRotationAnswer { operation := "refresh", refreshes := some [true] }).toOption.isNone

end Conformance
end ConnectedAccountsModel
