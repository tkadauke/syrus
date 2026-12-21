import Lean

/-!
# Repository role resolution agrees across Ruby predicates and SQL scopes

The model reduces direct membership and the best grant among all of a user's
teams to their highest roles. That is sufficient because every production
decision takes a maximum role or asks whether at least one grant reaches a
tier. Theorems cover every optional direct/team role and both global-admin
states. The conformance fixture exhausts the same finite domain against the
real Active Record methods and SQL relations.
-/

namespace SyrusModel
namespace RepositoryRoles

inductive Role where
  | read | write | admin
  deriving DecidableEq, Repr, Lean.ToJson, Lean.FromJson

def allRoles : List (Option Role) := [none, some .read, some .write, some .admin]

def rank : Role → Nat
  | .read => 0
  | .write => 1
  | .admin => 2

def maxRole : Option Role → Option Role → Option Role
  | none, role | role, none => role
  | some left, some right => some (if rank left >= rank right then left else right)

def effective (globalAdmin : Bool) (direct team : Option Role) : Option Role :=
  if globalAdmin then some .admin else maxRole direct team

def atLeast (role : Option Role) (tier : Role) : Bool :=
  role.any fun value => rank value >= rank tier

def accessibleSql (_globalAdmin : Bool) (direct team : Option Role) : Bool :=
  direct.isSome || team.isSome

def writableSql (globalAdmin : Bool) (direct team : Option Role) : Bool :=
  globalAdmin || atLeast direct .write || atLeast team .write

def policyScopeSql (_globalAdmin : Bool) (direct team : Option Role) : Bool :=
  atLeast direct .admin || atLeast team .admin

/-- Membership-scoped SQL relations agree with effective-role predicates for
non-global users. Global admins bypass per-record predicates but deliberately
do not bypass lookup scopes. The finite search exhausts all 32 inputs. -/
theorem ruby_sql_contract :
    [false, true].all (fun globalAdmin => allRoles.all fun direct => allRoles.all fun team =>
      (globalAdmin ||
        (accessibleSql globalAdmin direct team == (effective globalAdmin direct team).isSome &&
         policyScopeSql globalAdmin direct team == atLeast (effective globalAdmin direct team) .admin)) &&
      writableSql globalAdmin direct team == atLeast (effective globalAdmin direct team) .write &&
      accessibleSql globalAdmin direct team == (direct.isSome || team.isSome) &&
      policyScopeSql globalAdmin direct team == (atLeast direct .admin || atLeast team .admin)) = true := by decide

def raises (before after : Option Role) : Bool :=
  match before, after with
  | none, _ => true
  | some _, none => false
  | some left, some right => rank left <= rank right

def accessRank : Option Role → Nat
  | none => 0
  | some role => rank role + 1

def decisionsMonotone (globalAdmin : Bool) (beforeDirect beforeTeam afterDirect afterTeam : Option Role) : Bool :=
  accessRank (effective globalAdmin beforeDirect beforeTeam) <=
      accessRank (effective globalAdmin afterDirect afterTeam) &&
    (!accessibleSql globalAdmin beforeDirect beforeTeam ||
      accessibleSql globalAdmin afterDirect afterTeam) &&
    (!writableSql globalAdmin beforeDirect beforeTeam ||
      writableSql globalAdmin afterDirect afterTeam) &&
    (!policyScopeSql globalAdmin beforeDirect beforeTeam ||
      policyScopeSql globalAdmin afterDirect afterTeam)

/-- Raising a direct membership cannot lower the resolved optional role or any
of the accessible, writable, and policy-scope decisions. The finite `decide`
search exhausts 128 inputs: two global-admin states, four before roles, four
after roles, and four fixed best-team roles. -/
theorem raising_direct_is_monotone :
    [false, true].all (fun globalAdmin => allRoles.all fun before => allRoles.all fun after =>
      allRoles.all fun team => !raises before after ||
        decisionsMonotone globalAdmin before team after team) = true := by decide

/-- Raising the best applicable team grant cannot lower the resolved optional
role or any of the accessible, writable, and policy-scope decisions. The finite
`decide` search exhausts 128 inputs: two global-admin states, four fixed direct
roles, four before roles, and four after roles. -/
theorem raising_team_is_monotone :
    [false, true].all (fun globalAdmin => allRoles.all fun direct => allRoles.all fun before =>
      allRoles.all fun after => !raises before after ||
        decisionsMonotone globalAdmin direct before direct after) = true := by decide

/-- Global-admin predicate authority intentionally does not widen the
membership-scoped accessible relation. -/
example : (!((none : Option Role).isSome) && !((none : Option Role).isSome)) = true ∧
    (effective true none none).isSome = true := by decide

/-- The policy scope has the same intentional lookup restriction. -/
example : (atLeast (none : Option Role) .admin || atLeast none .admin) = false ∧
    atLeast (effective true none none) .admin = true := by decide

end RepositoryRoles
end SyrusModel
