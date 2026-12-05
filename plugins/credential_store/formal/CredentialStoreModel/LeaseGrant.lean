/-!
# A lease is granted only for a credential the caller may use

`Broker#authorized_credential!` resolves the reference, then refuses unless
the credential's scope is usable by the runtime context, and then unless
`denial_reason_for` is empty: not revoked, not expired, the requested type,
an allowed surface, an allowed consumer (typed, or raw wrappers only with
opt-in, never for plugin-managed types), the target constraints and any
custom validator. Every refusal records a denied access event.

A name resolves (`Broker.resolve_credential!`) among same-named credentials
that are live (not revoked, not expired) and usable by the context, to the
most specific scope: user (0), repository (1), team (2), instance (3). Two
usable at that level are `Ambiguous`. An id resolves to that credential if
the context may use it.

Proved for every set of up to three same-named candidates over the four
scopes, live or not, usable or not: a name never resolves to a credential the
context cannot use or that is not live (`resolves_usable_live`); it resolves
to the most specific usable live one (`resolves_most_specific`); and it is
ambiguous exactly when two share that level (`ambiguous_iff_tie`). The grant
check passes only when every condition holds (`grant_needs_every_check`).

By design: revoking or expiring the most specific credential makes the name
resolve to the next one (a team or instance credential of the same name),
which then still has to pass every check of its own.
-/

namespace CredentialStoreModel
namespace LeaseGrant

structure Cand where
  /-- `resolution_precedence`: 0 user, 1 repository, 2 team, 3 instance. -/
  prec : Fin 4
  usable : Bool
  live : Bool
  deriving DecidableEq, Repr

inductive Res where
  | found (c : Cand)
  | notFound
  | ambiguous
  deriving DecidableEq, Repr

def minPrec : List Cand → Option (Fin 4)
  | [] => none
  | c :: cs => match minPrec cs with
    | none => some c.prec
    | some p => some (if c.prec.val ≤ p.val then c.prec else p)

/-- `resolve_credential!` for a name. -/
def resolve (cands : List Cand) : Res :=
  let ok := cands.filter fun c => c.usable && c.live
  match minPrec ok with
  | none => .notFound
  | some p =>
    match ok.filter (·.prec == p) with
    | [c] => .found c
    | _ => .ambiguous

def allCands : List Cand :=
  (List.finRange 4).flatMap fun p => [true, false].flatMap fun u => [true, false].map fun l => ⟨p, u, l⟩

def sets : Nat → List (List Cand)
  | 0 => [[]]
  | n + 1 => [] :: (sets n).flatMap fun l => allCands.map (· :: l)

def okOf (cs : List Cand) : List Cand := cs.filter fun c => c.usable && c.live

/-- A found credential is usable and live. -/
def usableLive (_ : Unit) : Bool :=
  (sets 3).all fun cs => match resolve cs with
    | .found c => c.usable && c.live
    | _ => true

/-- It is of the lowest level among the usable live ones, and alone there;
`notFound` means none is usable and live. -/
def mostSpecific (_ : Unit) : Bool :=
  (sets 3).all fun cs => match resolve cs with
    | .found c => (okOf cs).all (fun d => c.prec.val ≤ d.prec.val) && ((okOf cs).filter (·.prec == c.prec)).length == 1
    | .notFound => (okOf cs).isEmpty
    | .ambiguous => true

/-- `ambiguous` exactly when two usable live ones tie at the lowest level. -/
def tieIsAmbiguous (_ : Unit) : Bool :=
  (sets 3).all fun cs =>
    let tie := match minPrec (okOf cs) with
      | some p => ((okOf cs).filter (·.prec == p)).length ≥ 2
      | none => false
    (resolve cs == .ambiguous) == tie

theorem resolves_usable_live : usableLive () = true := by native_decide
theorem resolves_most_specific : mostSpecific () = true := by native_decide
theorem ambiguous_iff_tie : tieIsAmbiguous () = true := by native_decide

/-- `authorized_credential!` after resolution: scope, then each denial. -/
structure Checks where
  usable : Bool
  notRevoked : Bool
  notExpired : Bool
  typeMatches : Bool
  surfaceAllowed : Bool
  consumerAllowed : Bool
  targetAllowed : Bool
  customAllowed : Bool
  deriving DecidableEq, Repr

def granted (k : Checks) : Bool :=
  if !k.usable then false
  else if !k.notRevoked then false
  else if !k.notExpired then false
  else if !k.typeMatches then false
  else if !k.surfaceAllowed then false
  else if !k.consumerAllowed then false
  else if !(k.targetAllowed && k.customAllowed) then false
  else true

def bools : List Bool := [true, false]

def allChecks : List Checks :=
  bools.flatMap fun a => bools.flatMap fun b => bools.flatMap fun c => bools.flatMap fun d =>
  bools.flatMap fun e => bools.flatMap fun f => bools.flatMap fun g => bools.map fun h =>
    ⟨a, b, c, d, e, f, g, h⟩

theorem grant_needs_every_check :
    allChecks.all (fun k => granted k == (k.usable && k.notRevoked && k.notExpired && k.typeMatches &&
      k.surfaceAllowed && k.consumerAllowed && k.targetAllowed && k.customAllowed)) = true := by
  native_decide

end LeaseGrant
end CredentialStoreModel
