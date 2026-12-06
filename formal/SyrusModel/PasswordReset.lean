/-!
# A password reset token changes the password at most once

`has_secure_password` derives the reset token from the password salt, so
any password change invalidates every earlier token. `AuthController#update_password`
(main `de6f67b708`, `c3dfd0a604`) resolves the token, then -- under the
user's row lock -- resolves it again and writes the new password only if
it still names the same user. `#validate_password` (new `GET
auth/passwords/:token`) only resolves the token and writes nothing.

Proved over every interleaving of two resets with the same token (each a
resolve, then a locked re-check and write) and a validate: the password is
changed at most once (`at_most_one_change`), a validate never changes it or
the token's validity (`validate_is_read_only`), and the token is invalid
after a change (`token_dies_with_the_change`). Without the locked re-check
both resets could write (`before_double_use`).
-/

namespace SyrusModel
namespace PasswordReset

inductive Ev where | resolve (r : Fin 2) | write (r : Fin 2) | validate deriving DecidableEq, Repr

structure S where
  /-- Password generation; the token was issued for generation 0. -/
  generation : Nat
  changes : Nat
  /-- Each reset's first resolve saw a valid token. -/
  resolved : Fin 2 → Bool

def valid (s : S) : Bool := s.generation == 0

def upd (f : Fin 2 → Bool) (i : Fin 2) (v : Bool) : Fin 2 → Bool := fun j => if j = i then v else f j

def step (locked : Bool) (s : S) : Ev → S
  | .resolve r => { s with resolved := upd s.resolved r (valid s) }
  | .write r =>
    if !s.resolved r then s
    else if locked && !valid s then s
    else { s with generation := s.generation + 1, changes := s.changes + 1 }
  | .validate => s

def run (locked : Bool) (s : S) : List Ev → S
  | [] => s
  | e :: es => run locked (step locked s e) es

def merge : List Ev → List Ev → List (List Ev)
  | [], ys => [ys]
  | xs, [] => [xs]
  | x :: xs, y :: ys => (merge xs (y :: ys)).map (x :: ·) ++ (merge (x :: xs) ys).map (y :: ·)

def orders : List (List Ev) :=
  (merge [.resolve 0, .write 0] [.resolve 1, .write 1]).flatMap fun es =>
    (List.range (es.length + 1)).map fun i => es.take i ++ [.validate] ++ es.drop i

def init : S := ⟨0, 0, fun _ => false⟩

def check1 (_ : Unit) : Bool := orders.all fun es => (run true init es).changes ≤ 1
def check2 (_ : Unit) : Bool := orders.all fun es =>
  let without := es.filter (· != .validate)
  (run true init es).changes == (run true init without).changes && (run true init es).generation == (run true init without).generation
def check3 (_ : Unit) : Bool := orders.all fun es => let r := run true init es; r.changes == 0 || !valid r
def check4 (_ : Unit) : Bool := orders.any fun es => (run false init es).changes == 2

theorem at_most_one_change : check1 () = true := by native_decide
theorem validate_is_read_only : check2 () = true := by native_decide
theorem token_dies_with_the_change : check3 () = true := by native_decide
theorem before_double_use : check4 () = true := by native_decide

end PasswordReset
end SyrusModel
