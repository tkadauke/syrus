/-!
# A password reset token is single-use and revokes old credentials

Both `PasswordsController#update` and `AuthController#update_password` delegate
to `PasswordResets::Consumer.call`. A caller first resolves the token, then the
consumer takes the user's row lock, resolves the token again, changes the
password, destroys every old session, revokes all API tokens and disconnects
every realtime connection authenticated as that user. Changing the password
salt invalidates the presented reset token.

The model covers the 48 executions made from every merge of two ordered
resolve/write pairs (six schedules), every assignment of the HTML or API
route to the two callers (four assignments), and both outcomes of the eager
remote disconnect. `single_use_and_revocation` proves
for every one of them that at most one reset succeeds and, after a success, no
session, API token or realtime connection that existed before it remains
authorized. Realtime authorization is fenced by the password digest captured
when the socket connected, so the property does not depend on remote disconnect
succeeding. Route-specific response rendering, invalid password parameters,
token expiry, and credentials created after the reset are outside the domain.

`before_double_use` keeps the counterexample for the implementation without
the locked token re-check. `before_credentials_survive` keeps the counterexample
for changing the password without revoking the three credential classes.
`before_socket_fence` shows the eager-disconnect failure without the digest fence.
-/

namespace SyrusModel
namespace PasswordReset

inductive Route where | html | api deriving DecidableEq, Repr

inductive Ev where | resolve (r : Fin 2) | write (r : Fin 2) | validate deriving DecidableEq, Repr

structure S where
  /-- Password generation; the token was issued for generation 0. -/
  generation : Nat
  changes : Nat
  /-- Each reset's first resolve saw a valid token. -/
  resolved : Fin 2 → Bool
  /-- Which real controller route submitted each reset. -/
  route : Fin 2 → Route
  oldSessionAuthorized : Bool
  /-- The encrypted Default token on the user. -/
  oldApiTokenAuthorized : Bool
  /-- Whether any pre-reset named token survives the owner-scoped bulk deletion. -/
  oldNamedTokenAuthorized : Bool
  oldRealtimeAuthorized : Bool

def valid (s : S) : Bool := s.generation == 0

def upd (f : Fin 2 → Bool) (i : Fin 2) (v : Bool) : Fin 2 → Bool := fun j => if j = i then v else f j

/-- Both controller branches call this same consumer transition. -/
def consume (recheck revoke socketFence disconnectSucceeds : Bool) (s : S) : Route → S
  | .html | .api =>
    if recheck && !valid s then s
    else
      { s with
        generation := s.generation + 1
        changes := s.changes + 1
        oldSessionAuthorized := if revoke then false else s.oldSessionAuthorized
        oldApiTokenAuthorized := if revoke then false else s.oldApiTokenAuthorized
        oldNamedTokenAuthorized := if revoke then false else s.oldNamedTokenAuthorized
        oldRealtimeAuthorized :=
          if revoke && (socketFence || disconnectSucceeds) then false else s.oldRealtimeAuthorized }

def stepWith (recheck revoke socketFence disconnectSucceeds : Bool) (s : S) : Ev → S
  | .resolve r => { s with resolved := upd s.resolved r (valid s) }
  | .write r => if !s.resolved r then s else
      consume recheck revoke socketFence disconnectSucceeds s (s.route r)
  | .validate => s

/-- Compatibility entry point used by the executable oracle. -/
def step (locked : Bool) (s : S) : Ev → S := stepWith locked true true true s

def runWith (recheck revoke socketFence disconnectSucceeds : Bool) (s : S) : List Ev → S
  | [] => s
  | e :: es => runWith recheck revoke socketFence disconnectSucceeds
      (stepWith recheck revoke socketFence disconnectSucceeds s e) es

def run (locked : Bool) (s : S) (events : List Ev) : S := runWith locked true true true s events

def merge : List Ev → List Ev → List (List Ev)
  | [], ys => [ys]
  | xs, [] => [xs]
  | x :: xs, y :: ys => (merge xs (y :: ys)).map (x :: ·) ++ (merge (x :: xs) ys).map (y :: ·)

def resetOrders : List (List Ev) := merge [.resolve 0, .write 0] [.resolve 1, .write 1]

/-- Retained for the read-only validation oracle's 30 schedules. -/
def orders : List (List Ev) :=
  resetOrders.flatMap fun es =>
    (List.range (es.length + 1)).map fun i => es.take i ++ [.validate] ++ es.drop i

def routeAssignments : List (Fin 2 → Route) :=
  [ fun _ => .html,
    fun i => if i = 0 then .html else .api,
    fun i => if i = 0 then .api else .html,
    fun _ => .api ]

def initFor (routes : Fin 2 → Route) : S := ⟨0, 0, fun _ => false, routes, true, true, true, true⟩

/-- Retained for the executable oracle, whose requests are API requests. -/
def init : S := initFor fun _ => .api

def credentialsRevoked (s : S) : Bool :=
  !s.oldSessionAuthorized && !s.oldApiTokenAuthorized && !s.oldNamedTokenAuthorized && !s.oldRealtimeAuthorized

def safetyHolds (recheck revoke socketFence : Bool) : Bool := routeAssignments.all fun routes =>
  resetOrders.all fun events =>
    [false, true].all fun disconnectSucceeds =>
    let result := runWith recheck revoke socketFence disconnectSucceeds (initFor routes) events
    result.changes ≤ 1 && (result.changes == 0 || (!valid result && credentialsRevoked result))

/-- Exhaustively checks the finite 48-execution domain documented above. -/
theorem single_use_and_revocation : safetyHolds true true true = true := by native_decide
theorem token_dies_with_the_change : orders.all (fun events => let r := run true init events; r.changes == 0 || !valid r) = true := by native_decide
theorem validate_is_read_only : orders.all (fun events =>
  let without := events.filter (· != .validate)
  (run true init events).changes == (run true init without).changes &&
    (run true init events).generation == (run true init without).generation) = true := by native_decide
theorem before_double_use : safetyHolds false true true = false := by native_decide
theorem before_credentials_survive : safetyHolds true false true = false := by native_decide
theorem before_socket_fence : safetyHolds true true false = false := by native_decide

end PasswordReset
end SyrusModel
